import CoreGraphics

/// The front of a streaming reply that has finished fading in, so it can be laid out once instead of on every snapshot.
/// It is cut at blank lines between two blocks whose spacing is known from the theme (paragraph, heading 1 to 3, fenced
/// code), so the pieces stack exactly as the whole renders. Lists, quotes, tables and the like stay in the live tail.
/// Scanning is incremental: O(new bytes) per update plus an O(n) append-only check.
@MainActor
final class SettledPrefix {
    struct Cut: Equatable {
        /// UTF-8 offset where the next piece starts.
        var offset: Int
        /// Space above that piece: the larger of the margins the theme gives the two blocks it separates.
        var gap: CGFloat
    }

    /// A glyph finishes fading `GlyphReveal.maxStagger + wordFadeDuration` after it arrives; the rest covers the layout before it is counted.
    static let settleDelay = GlyphReveal.maxStagger + RickMotion.wordFadeDuration + 0.1

    private struct Margins { var top: CGFloat?; var bottom: CGFloat?; var isParagraph = false }
    private struct Candidate { var cut: Cut; var found: Double }

    /// Settled cuts in text order; the live tail starts at the last one.
    private(set) var cuts: [Cut] = []
    private var seen = ""
    private var scanned = 0
    private var fence: (mark: UInt8, length: Int)?
    private var open: Margins?
    private var closed: Margins?
    private var pending: [Candidate] = []

    /// When the oldest cut that is not settled yet becomes settled, in `systemUptime` seconds.
    var due: Double? { pending.first.map { $0.found + Self.settleDelay } }

    /// A text that is not an extension of the last one starts over.
    func update(_ text: String, now: Double) {
        if !text.utf8.starts(with: seen.utf8) { reset() }
        seen = text
        let bytes = Array(text.utf8.dropFirst(scanned))
        var start = 0
        while let end = bytes[start...].firstIndex(of: 10) {
            scan(bytes[start..<end], at: scanned + start, now: now)
            start = end + 1
        }
        scanned += start
        promote(now: now)
    }

    func promote(now: Double) {
        while let first = pending.first, first.found + Self.settleDelay <= now {
            cuts.append(first.cut)
            pending.removeFirst()
        }
    }

    private func reset() {
        cuts = []; scanned = 0; fence = nil; open = nil; closed = nil; pending = []
    }

    private func scan(_ line: ArraySlice<UInt8>, at offset: Int, now: Double) {
        if let fence {
            if Self.closes(line, fence) { self.fence = nil }
            return
        }
        if line.allSatisfy(Self.isSpace) {
            if let open { closed = open }
            open = nil
            return
        }
        if open == nil {
            let margins = Self.margins(of: line)
            if let above = closed?.bottom, let below = margins.top {
                pending.append(Candidate(cut: Cut(offset: offset, gap: max(above, below)), found: now))
            }
            closed = nil
            open = margins
        } else if !(open!.isParagraph && Self.isPlain(line)) {
            open!.bottom = nil
        }
        fence = Self.opening(line)
    }

    /// Margins from `Theme.rick`: paragraph 0/10, heading 1 to 3 as set there, code block 6/6. Nil where the block is anything else.
    private static func margins(of line: ArraySlice<UInt8>) -> Margins {
        guard let first = line.first, !isSpace(first) else { return Margins() }
        if opening(line) != nil { return Margins(top: 6, bottom: 6) }
        if first == UInt8(ascii: "#") {
            let level = line.prefix(while: { $0 == UInt8(ascii: "#") }).count
            let after = line.dropFirst(level).first
            guard level <= 3, after == nil || isSpace(after!) else { return Margins() }
            return Margins(top: [8, 6, 4][level - 1], bottom: [6, 5, 4][level - 1])
        }
        return isPlain(line) ? Margins(top: 0, bottom: 10, isParagraph: true) : Margins()
    }

    /// Paragraph text no other block syntax can claim, and no image, which renders as its own block.
    private static func isPlain(_ line: ArraySlice<UInt8>) -> Bool {
        guard let start = line.firstIndex(where: { !isSpace($0) }) else { return false }
        let rest = line[start...]
        if containsImage(line) { return false }
        let c = rest.first!
        let next = rest.dropFirst().first
        switch c {
        case UInt8(ascii: "#"), UInt8(ascii: ">"), UInt8(ascii: "+"), UInt8(ascii: "|"), UInt8(ascii: "<"),
             UInt8(ascii: "="), UInt8(ascii: "!"), UInt8(ascii: "-"), UInt8(ascii: "["):
            return false
        case UInt8(ascii: "*"):
            return !isThematicBreak(rest) && next.map { !isSpace($0) } == true
        case UInt8(ascii: "_"):
            return !isThematicBreak(rest)
        case UInt8(ascii: "`"), UInt8(ascii: "~"):
            return opening(rest) == nil
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            let digits = rest.prefix(while: { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
            let after = rest.dropFirst(digits.count)
            guard digits.count <= 9, let mark = after.first, mark == UInt8(ascii: ".") || mark == UInt8(ascii: ")") else { return true }
            return after.dropFirst().first.map { !isSpace($0) } ?? false
        default:
            return true
        }
    }

    private static func containsImage(_ line: ArraySlice<UInt8>) -> Bool {
        zip(line, line.dropFirst()).contains { $0 == UInt8(ascii: "!") && $1 == UInt8(ascii: "[") }
    }

    private static func isThematicBreak(_ line: ArraySlice<UInt8>) -> Bool {
        let marks = line.filter { !isSpace($0) }
        return marks.count >= 3 && Set(marks).count == 1
    }

    private static func opening(_ line: ArraySlice<UInt8>) -> (mark: UInt8, length: Int)? {
        guard let start = line.firstIndex(where: { !isSpace($0) }) else { return nil }
        let rest = line[start...]
        guard let mark = rest.first, mark == UInt8(ascii: "`") || mark == UInt8(ascii: "~") else { return nil }
        let length = rest.prefix(while: { $0 == mark }).count
        guard length >= 3, mark == UInt8(ascii: "~") || !rest.dropFirst(length).contains(mark) else { return nil }
        return (mark, length)
    }

    private static func closes(_ line: ArraySlice<UInt8>, _ fence: (mark: UInt8, length: Int)) -> Bool {
        guard let start = line.firstIndex(where: { !isSpace($0) }) else { return false }
        let rest = line[start...]
        let length = rest.prefix(while: { $0 == fence.mark }).count
        return length >= fence.length && rest.dropFirst(length).allSatisfy(isSpace)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 13 }
}
