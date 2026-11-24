import Foundation

/// Takes the pointing and ink tags out of a streamed reply and turns each into a `ReplyCue`.
///
/// Tags are `[point:12]` (a control of the glance), `[point:text:Export]` (a label on screen), `[point:@640,360]` (a pixel of the glance) or `[point:@640,360,d2]` (a screen point
/// on display 2), each with an optional `|note` of at most `ReplyCue.noteLimit` characters; `[ink:box|arrow|circle|underline:<target>]` (ink only); and `[clear]`.
/// A tag is one line of at most `byteLimit` UTF-8 bytes, a reply holds at most `cueLimit` cues, and a bracket inside a code fence (backticks or tildes) or an inline code span is plain text.
/// Only the verbs above open a tag, so prose brackets, JSON arrays and markdown links are never touched: a tag right before `(` is a link label and stays text. A tag with the right verb and a wrong body is dropped without a cue.
/// A removed tag takes one neighboring space with it.
///
/// The input is the reply so far, as the model sends it. Each snapshot normally extends the last, so a scan resumes where the last one ended, O(new bytes). A snapshot that does
/// not extend the last, as when a round restarts or a status line is cut, is scanned again from the start, O(n), and never repeats a cue already returned.
/// A tag still being written is held out of the text until it resolves, or until the reply is final.
struct ReplyTags {
    static let byteLimit = 96
    static let cueLimit = 8
    /// Bytes at the end of the last scan compared against the next snapshot, to tell a snapshot that extends it from a different text.
    private static let tailCheck = 64
    private static let verbs = ["[point:", "[ink:", "[clear]"].map { Array($0.utf8) }

    private var scanned = 0
    private var clean: [UInt8] = []
    private var removed = false
    private var tail: ArraySlice<UInt8> = []
    /// Raw offset of the `[` of a tag still open.
    private var tag: Int?
    /// Cues found in this scan, and the most the caller has been given from any scan. A cue is new when its place in the scan is past `given`.
    private var found = 0, given = 0
    private var fence = 0, span = 0, ticks = 0, ticksStartLine = false, lineStart = true
    /// The character of the fence line being read (`ticks` of it) and of the open fence.
    private var tickByte: UInt8 = 0, fenceByte: UInt8 = 0
    /// After a tag took the space before it: put one back when a word follows. After a tag at the start of a line: skip the space after it.
    private var glueNext = false, dropNextSpace = false

    /// `raw` is the whole reply so far. Returns it without tags, and the cues first found in this snapshot, in order.
    mutating func accept(snapshot raw: String, final: Bool) -> (text: String, cues: [ReplyCue]) {
        var raw = raw
        let cues = raw.withUTF8 { bytes -> [ReplyCue] in
            if bytes.count < scanned || !bytes[(scanned - tail.count)..<scanned].elementsEqual(tail) { reset() }
            let cues = scan(bytes, final: final)
            tail = ArraySlice(bytes[max(0, scanned - Self.tailCheck)..<scanned])
            return cues
        }
        return (removed || tag != nil ? String(decoding: clean, as: UTF8.self) : raw, cues)
    }

    private mutating func reset() {
        self = ReplyTags(given: given)
    }

    init(given: Int = 0) { self.given = given }

    private mutating func scan(_ bytes: UnsafeBufferPointer<UInt8>, final: Bool) -> [ReplyCue] {
        var cues: [ReplyCue] = []
        var i = scanned
        var end = bytes.count
        while true {
            while i < end {
                let byte = bytes[i]
                if let start = tag {
                    if byte == UInt8(ascii: "]"), let body = Self.body(of: bytes[start...i]) {
                        if i + 1 < bytes.count ? bytes[i + 1] == UInt8(ascii: "(") : !final {
                            // A markdown link is plain text. The byte after the bracket may not have arrived, so the next scan starts at the bracket.
                            if i + 1 < bytes.count { tag = nil; emit(bytes[start]); i = start + 1; continue }
                            end = i
                            break
                        }
                        tag = nil
                        if let cue = Self.parse(body) { place(cue, into: &cues) }
                        takeSpace()
                    } else if byte == UInt8(ascii: "\n") || i - start + 1 >= Self.byteLimit || !Self.opens(bytes[start...i]) {
                        tag = nil; emit(bytes[start]); i = start
                    }
                    i += 1
                    continue
                }
                if byte == UInt8(ascii: "`") || byte == UInt8(ascii: "~") {
                    if ticks > 0, byte != tickByte { settleTicks() }
                    if ticks == 0 { ticksStartLine = lineStart; tickByte = byte }
                    ticks += 1; lineStart = false
                    emit(byte); i += 1
                    continue
                }
                settleTicks()
                if byte == UInt8(ascii: "["), fence == 0, span == 0 { tag = i; lineStart = false; i += 1; continue }
                if byte == UInt8(ascii: "\n") { lineStart = true; if fence == 0 { span = 0 } }
                else if byte != UInt8(ascii: " "), byte != UInt8(ascii: "\t") { lineStart = false }
                emit(byte); i += 1
            }
            guard final, let start = tag else { break }
            tag = nil; emit(bytes[start]); i = start + 1
        }
        scanned = end
        return cues
    }

    private mutating func settleTicks() {
        guard ticks > 0 else { return }
        if fence > 0 { if ticksStartLine, tickByte == fenceByte, ticks >= fence { fence = 0 } }
        else if ticksStartLine, ticks >= 3 { (fence, fenceByte) = (ticks, tickByte) }
        else if tickByte == UInt8(ascii: "`") {
            if span == 0 { span = ticks } else if span == ticks { span = 0 }
        }
        ticks = 0
    }

    private mutating func emit(_ byte: UInt8) {
        if dropNextSpace { dropNextSpace = false; if byte == UInt8(ascii: " ") { return } }
        if glueNext {
            glueNext = false
            if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "z")).contains(byte) { clean.append(UInt8(ascii: " ")) }
        }
        clean.append(byte)
    }

    /// A removed tag takes the space before it, or at the start of a line the space after it.
    private mutating func takeSpace() {
        removed = true
        if clean.last == UInt8(ascii: " ") { clean.removeLast(); glueNext = true }
        else if clean.isEmpty || clean.last == UInt8(ascii: "\n") { dropNextSpace = true }
    }

    private mutating func place(_ cue: ReplyCue, into cues: inout [ReplyCue]) {
        guard found < Self.cueLimit else { return }
        found += 1
        guard found > given else { return }
        given = found
        var cue = cue
        cue.at = clean.count - clean.reversed().prefix { [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n")].contains($0) }.count
        cues.append(cue)
    }

    /// Whether the bytes of an open tag so far still lead to one of the verbs.
    private static func opens(_ prefix: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        verbs.contains { $0.starts(with: prefix) || prefix.starts(with: $0) }
    }

    /// The text between the brackets of a closed tag when it opens with a verb, else nil: `[point]`, `[x]` and `[clear up]` are prose.
    private static func body(of tag: Slice<UnsafeBufferPointer<UInt8>>) -> String? {
        let inner = String(decoding: tag.dropFirst().dropLast(), as: UTF8.self)
        return ["point:", "ink:", "clear"].contains { inner.hasPrefix($0) && ($0 != "clear" || inner == $0) } ? inner : nil
    }

    /// The cue a tag's body, the text between the brackets, says; nil when it is malformed. `at` is left for the caller.
    static func parse(_ body: String) -> ReplyCue? {
        if body == "clear" { return ReplyCue(action: .clear, at: 0) }
        if body.hasPrefix("point:") {
            guard let (target, note) = targetAndNote(body.dropFirst(6)) else { return nil }
            return ReplyCue(action: .point, target: target, note: note, at: 0)
        }
        let rest = body.dropFirst(4)
        guard body.hasPrefix("ink:"), let colon = rest.firstIndex(of: ":"), let mark = ReplyCue.Mark(rawValue: String(rest[..<colon])),
              let (target, note) = targetAndNote(rest[rest.index(after: colon)...]) else { return nil }
        return ReplyCue(action: .ink, mark: mark, target: target, note: note, at: 0)
    }

    private static func targetAndNote(_ text: Substring) -> (ReplyCue.Target, String?)? {
        let parts = text.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let note = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        guard note.count <= ReplyCue.noteLimit, let target = target(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
        return (target, note.isEmpty ? nil : note)
    }

    private static func target(_ text: String) -> ReplyCue.Target? {
        if (1...6).contains(text.count), text.allSatisfy(\.isASCIIDigit), let id = Int(text) { return .control(id) }
        if text.hasPrefix("text:") {
            let label = text.dropFirst(5).trimmingCharacters(in: .whitespaces)
            return label.isEmpty ? nil : .text(label)
        }
        guard text.hasPrefix("@") else { return nil }
        let parts = text.dropFirst().split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard (2...3).contains(parts.count), let x = number(parts[0]), let y = number(parts[1]) else { return nil }
        guard parts.count == 3 else { return .pixel(x: x, y: y, display: nil) }
        guard parts[2].hasPrefix("d"), parts[2].count <= 3, parts[2].dropFirst().allSatisfy(\.isASCIIDigit), let display = Int(parts[2].dropFirst()), display >= 1 else { return nil }
        return .pixel(x: x, y: y, display: display)
    }

    /// A plain decimal such as `640` or `12.5`: no sign, exponent, `nan` or `inf`.
    private static func number(_ text: String) -> Double? {
        guard let first = text.first, first.isASCIIDigit, text.count <= 9, text.allSatisfy({ $0.isASCIIDigit || $0 == "." }), text.filter({ $0 == "." }).count <= 1 else { return nil }
        return Double(text)
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
