import Foundation
import NaturalLanguage
import RHome

/// Phrase lists that come from the String Catalog, one string per list with phrases separated by `|`, so a locale adds its own words without code changes.
public enum PhraseList {
    /// The words of `text` joined by single spaces, compared the way the current locale compares: case- and accent-insensitive.
    /// Curly apostrophes read as straight ones and punctuation separates words.
    public static func normalize(_ text: String) -> String { words(text).joined(separator: " ") }

    public static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
    }

    /// The phrases of one `a|b|c` string, each normalized the same way as the text it will be compared with.
    public static func set(_ list: String) -> Set<String> {
        Set(list.split(separator: "|").map { normalize(String($0)) }.filter { !$0.isEmpty })
    }
}

/// What a person said to a read-back. Approval needs the whole utterance to be an approving phrase, after leading filler (um, so, well) and hedges (okay, sure, fine), which never decide on their own.
/// "yes, delete everything" and "yes no" are unclear. A refusal only needs to start the utterance, because a wrong "no" costs a repeat and a wrong "yes" costs an action.
public enum SpokenAnswer: Equatable, Sendable {
    case confirm, deny, unclear

    private static let skipped = PhraseList.set(String(localized: "spoken.answer.filler", defaultValue: "um|uh|er|so|well|hmm|okay|ok|sure|fine", bundle: .module, comment: "Filler and hedge words, separated by |, lowercase, no punctuation. A reply to an approval question may start with these; they never approve or deny on their own."))
    private static let approving = PhraseList.set(String(localized: "spoken.answer.approving", defaultValue: "confirm|yes|yeah|yep|yup|allow|approve|approved|go ahead|do it|yes please|please do", bundle: .module, comment: "Whole replies that approve an action, separated by |, lowercase, no punctuation. The person's entire reply must equal one of these, so only list phrases that are unmistakably a yes by themselves."))
    private static let denyingWords = PhraseList.set(String(localized: "spoken.answer.denyingWords", defaultValue: "no|nope|don't|dont|stop|deny|cancel|never", bundle: .module, comment: "Single words that refuse an action when a reply starts with one, separated by |, lowercase, no punctuation."))
    private static let denyingPhrases = PhraseList.set(String(localized: "spoken.answer.denyingPhrases", defaultValue: "do not|skip it", bundle: .module, comment: "Multi-word openings that refuse an action when a reply starts with one, separated by |, lowercase, no punctuation."))

    public init(heard: String) {
        let words = Array(PhraseList.words(heard).drop(while: Self.skipped.contains))
        let rest = words.joined(separator: " ")
        if Self.approving.contains(rest) { self = .confirm }
        else if words.first.map(Self.denyingWords.contains) == true || Self.denyingPhrases.contains(where: { rest == $0 || rest.hasPrefix($0 + " ") }) { self = .deny }
        else { self = .unclear }
    }
}

/// A message that only says to stop. Only a whole utterance that is exactly a stop phrase stops the run; "stop the music" or "no" is a new instruction.
public enum SpokenStop {
    private static let phrases = PhraseList.set(String(localized: "spoken.stop.phrases", defaultValue: "stop|cancel|stop it|never mind|nevermind|abort", bundle: .module, comment: "Whole messages that only tell Rick to stop its reply, separated by |, lowercase, no punctuation. Anything longer is a new instruction, so list only phrases that mean stop by themselves."))

    public static func matches(_ heard: String) -> Bool { phrases.contains(PhraseList.normalize(heard)) }

    private static let everythingPhrases = PhraseList.set(String(localized: "spoken.stop.everything", defaultValue: "stop everything|stop everything now|stop all|emergency stop", bundle: .module, comment: "Whole messages that stop all of Rick's activity, separated by |, lowercase, no punctuation."))
    private static let addressing = PhraseList.set(String(localized: "spoken.stop.addressing", defaultValue: "rick|hey|ok|okay|please", bundle: .module, comment: "Words that may come before a stop-everything phrase to address Rick, separated by |, lowercase, no punctuation."))

    private static let clearMarksPhrases = PhraseList.set(String(localized: "spoken.stop.clearMarks", defaultValue: "clear the marks|clear marks|clear the drawings|clear drawings|clear the ink|erase the marks|erase the drawings|remove the marks|remove the drawings", bundle: .module, comment: "Whole messages that only tell Rick to wipe the marks and drawings it put on screen, separated by |, lowercase, no punctuation."))

    /// Wipes Rick's marks from the screen. The whole utterance must be the phrase, optionally addressed to Rick: "clear the drawings in the notes app" is a new instruction.
    public static func clearsMarks(_ heard: String) -> Bool {
        var words = PhraseList.words(heard)[...]
        while let first = words.first, addressing.contains(first) { words.removeFirst() }
        return clearMarksPhrases.contains(words.joined(separator: " "))
    }

    /// Stops all of Rick's activity, not just the reply. The whole utterance must be the phrase, optionally addressed to Rick: "stop everything in this folder" is a new instruction.
    public static func everything(_ heard: String) -> Bool {
        var words = PhraseList.words(heard)[...]
        while let first = words.first, addressing.contains(first) { words.removeFirst() }
        return everythingPhrases.contains(words.joined(separator: " "))
    }
}

/// Rewrites text for the ear: no secrets, no full paths, no web addresses beyond the host, no markup, and a bounded length.
public enum SpokenText {
    public struct Line: Equatable, Sendable {
        public var text: String
        /// False when something was hidden or cut, so what was heard is not everything that will happen.
        public var complete: Bool
    }

    private static let url = NSRegularExpression.constant(#"https?://[^\s'"<>)\]]+"#)
    private static let path = NSRegularExpression.constant(#"(?<![\w.])(?:~|\.{1,2})?(?:/[^/\s'"`,;)\]]+)+/?"#)
    private static let relativePath = NSRegularExpression.constant(#"(?<![\w.~/])(?:[\w.-]+/)+[\w.-]*\w\.[A-Za-z]\w{0,7}\b"#)
    private static let link = NSRegularExpression.constant(#"\[([^\]]*)\]\([^)]*\)"#)
    private static let fence = NSRegularExpression.constant(#"```.*?(?:```|\z)"#, options: [.dotMatchesLineSeparators])
    private static let inlineCode = NSRegularExpression.constant(#"`[^`\n]*`"#)
    private static let secretCue = NSRegularExpression.constant(#"(?i)\b(?:\#(SecretGuard.credentialCue))\b[*_`]*\s*(?:(?:is|are|was)\s*)?[*_`]*:[*_`\s]*$"#)
    private static let marks = NSRegularExpression.constant(#"(?m)^\s*(?:[-*+>]|#{1,6}|\d+\.)\s+|[`*_]{1,3}"#)

    /// Replaces each match with `with(whole match, group 1)`. Back to front, so earlier ranges stay valid. O(n).
    private static func replace(_ expression: NSRegularExpression, in text: String, _ with: (String, String) -> String) -> String {
        var out = text
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let group = match.numberOfRanges > 1 ? Range(match.range(at: 1), in: text).map { String(text[$0]) } : nil
            out.replaceSubrange(range, with: with(String(text[range]), group ?? ""))
        }
        return out
    }

    private static let destinations = ["to ", "into ", "as ", "write ", "save ", "create ", "overwrite "]

    /// A folder or file under `home` said from the home folder down, so two folders with the same name are told apart. Nil when it is elsewhere or too deep to say.
    private static func fromHome(_ path: String, home: String) -> String? {
        let below = path.hasPrefix("~/") ? path.dropFirst(2) : path.hasPrefix(home + "/") ? path.dropFirst(home.count + 1) : nil
        guard let parts = below?.split(separator: "/"), !parts.isEmpty, parts.count <= 5, !parts.contains(where: { $0.hasPrefix(".") }) else { return nil }
        return (["home"] + parts).joined(separator: ", ")
    }

    /// One line of prose made safe to say. A path where something will be put is said from the home folder down; when that cannot be said whole the line is incomplete.
    /// O(n) in the line length.
    static func speakable(_ line: String, home: String = NSHomeDirectory()) -> Line {
        let words = line.split(separator: " ", omittingEmptySubsequences: false).map { SecretGuard.looksSecret(String($0)) ? nil : String($0) }
        var text = words.map { $0 ?? "a hidden value" }.joined(separator: " ")
        if SecretGuard.looksSecret(text) { return Line(text: "something I will not read aloud", complete: false) }
        text = replace(url, in: text) { whole, _ in URL(string: whole)?.host ?? "a link" }
        let puts = destinations.contains { text.lowercased().hasPrefix($0) }
        var whole = !words.contains { $0 == nil }
        text = replace(path, in: text) { found, _ in
            let last = found.split(separator: "/").last.map(String.init) ?? "a folder"
            guard puts else { return last }
            if let said = fromHome(found, home: home) { return said }
            whole = false
            return last
        }
        text = replace(relativePath, in: text) { found, _ in puts ? found : found.split(separator: "/").last.map(String.init) ?? found }
        return Line(text: text, complete: whole)
    }

    static func clip(_ text: String, to limit: Int) -> (text: String, cut: Bool) {
        guard text.count > limit else { return (text, false) }
        let head = text.prefix(limit)
        return (String(head.lastIndex(where: \.isWhitespace).map { head[..<$0] } ?? head).trimmingCharacters(in: .whitespaces), true)
    }

    /// What Rick says before it listens for a yes: every line of the card up to its first blank line, so the command, recipient or destination is heard,
    /// not only the title. Text after the blank line (a mail body, file contents) stays on screen. Code over several lines is never read, so it cannot be approved by voice.
    /// A watch's instructions will run later on their own, and nothing to read is nothing to approve, so neither is approved by voice. It never says a secret or a full path.
    public static func readBack(tool: String, action: String, summary: String, key: String, limit: Int = 240, home: String = NSHomeDirectory()) -> Line {
        let lines = (summary.components(separatedBy: "\n\n").first ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let parts = lines.map { speakable($0, home: home) }
        let verbatim = lines.first?.hasSuffix(":") == true && lines.count > 2
        let spoken = Line(text: parts.reduce("") { $0.isEmpty ? $1.text : $0 + ($0.hasSuffix(":") ? " " : ". ") + $1.text },
                          complete: !lines.isEmpty && parts.allSatisfy(\.complete) && !verbatim && lines.last?.hasSuffix("…") != true && tool != "watch" && !(tool == "claude" && action == "edit"))
        let clipped = clip(spoken.text, to: limit)
        let body = clipped.text.trimmingCharacters(in: CharacterSet(charactersIn: ".:; "))
        guard spoken.complete, !clipped.cut else {
            return Line(text: "\(body.isEmpty ? "" : body + ", and more. ")I cannot read all of this aloud, so check the screen. Hold \(key) and say deny to stop it.", complete: false)
        }
        return Line(text: "\(body). Hold \(key) and say confirm, or say deny.", complete: true)
    }

    /// True when `line` ends by announcing a secret ("Your password is:"), so the value on the next line must not be said.
    static func endsWithSecretCue(_ line: String) -> Bool {
        secretCue.hasMatch(in: line)
    }

    /// One piece of markdown as it is said: links reduced to their label, inline code dropped, markup dropped, secrets and paths removed. Nil when nothing worth saying is left.
    static func aloud(_ line: String) -> String? {
        var plain = replace(link, in: line) { _, label in label }
        let prose = replace(inlineCode, in: plain) { _, _ in "" }
        if prose != plain, !prose.contains(where: { $0.isLetter || $0.isNumber }) { return "a command" }
        plain = replace(marks, in: prose) { _, _ in "" }
        let said = speakable(plain.trimmingCharacters(in: .whitespaces)).text
        return said.contains { $0.isLetter || $0.isNumber } ? said : nil
    }

    /// A reply as it is said: code blocks and links shortened, markup dropped, secrets and paths removed, long replies cut with a pointer to the screen. Nil when nothing is left.
    public static func reply(_ text: String, limit: Int = 600) -> String? {
        let plain = replace(fence, in: text) { _, _ in " a code block " }
        var valueNext = false
        let sentence = plain.split(separator: "\n").compactMap { raw -> String? in
            if valueNext, raw.contains(where: { !$0.isWhitespace }) { valueNext = false; return nil }
            valueNext = valueNext || endsWithSecretCue(String(raw))
            return aloud(String(raw))
        }.joined(separator: ". ")
        let clipped = clip(sentence, to: limit)
        guard !clipped.text.isEmpty else { return nil }
        return clipped.cut ? clipped.text + ". The rest is on screen." : clipped.text
    }
}

/// Turns the growing text of one reply into sentences to say as they complete, so Rick starts talking before the reply is done.
/// A sentence is said only once its end has arrived, so a half secret or half path is never read. Snapshots are cumulative across tool steps; each is read from where the last stopped.
/// A sentence that runs long is cut at a comma, semicolon or colon once `clauseFrom` characters are in, and at a space once `cap` are, so speech never waits for a full stop that is far off.
/// Until something has been said the first two are `firstClauseFrom` and `firstCap`, so the first words start after a clause or about ten words, not a whole sentence.
/// Abbreviations (Dr., e.g., p.m.), initials and decimals do not end a sentence. Nothing is cut inside inline code or a link label.
/// Code blocks, lists and tables are skipped and stay on screen. A sentence still running when a tool starts is dropped. At most `budget` characters and `maxSentences` sentences are said per reply.
/// Every byte of the text is looked at once, so a reply costs O(n) however it is split into snapshots.
public struct SpokenStream: Sendable {
    public static let tail = "The rest is on screen."
    /// Characters of a sentence before a comma may end a spoken piece.
    static let clauseFrom = 80
    /// Characters of a sentence before the next space ends a spoken piece.
    static let cap = 240
    /// The same two limits for the first piece of a reply. Not measured.
    static let firstClauseFrom = 20
    static let firstCap = 60
    /// How much of a line is looked at to tell a code fence, list item or table row from prose.
    private static let head = 80
    /// Bytes compared to tell that a snapshot still continues the text read so far.
    private static let window = 64

    private enum Mark { case stop(at: Int), clause(at: Int) }
    private enum Verdict { case yes, no, wait }
    private struct Cut {
        enum Kind { case line, sentence, fragment }
        var end: Int, next: Int, kind: Kind
        var lineStart: Bool
    }

    private let budget: Int
    private let maxSentences: Int
    private var seen = ""
    /// How many utf8 bytes of `seen` are done with: said, skipped or dropped.
    private var consumed = 0
    /// How many utf8 bytes of `seen` have been looked at for a place to cut. At least `consumed`; the bytes between hold no cut yet.
    private var scanned = 0
    private var mark: Mark?
    private var inCode = false
    private var inLabel = false
    /// False after a cut in the middle of a line, so the rest of that line is never mistaken for a list item or a fence.
    private var lineStart = true
    private var inFence = false
    /// The line before was a secret cue such as "Your password is:", so the value on this one is dropped unread.
    private var dropNextLine = false
    private var saidCodeBlock = false
    /// Pieces cut from a sentence that was still running; they do not use up `maxSentences`.
    private var continuations = 0
    private var said = 0
    private var sentences = 0
    private var exhausted = false

    /// The UTF-8 range of the snapshot each piece handed out so far was said from, in order, nil for a line of its own such as `tail`.
    public private(set) var sources: [Range<Int>?] = []
    /// How many snapshots did not continue the text read so far, so what was read of it is rewritten.
    public private(set) var rewrites = 0

    public init(budget: Int = 700, maxSentences: Int = 6) { self.budget = budget; self.maxSentences = maxSentences }

    /// True once anything of this reply was handed out to be said.
    public var hasSpoken: Bool { sentences > 0 }
    /// UTF-8 bytes of the snapshot that will not be said from here on: said, skipped or dropped. What lies past them may still be said.
    public var decided: Int { consumed }

    /// Marks text that was on screen before this reply was spoken, so joining a reply part way never re-reads it.
    public mutating func skip(_ snapshot: String) {
        seen = snapshot
        consume(to: snapshot.utf8.count)
        inFence = snapshot.split(whereSeparator: \.isNewline).reduce(false) { open, line in
            let trimmed = line.drop(while: \.isWhitespace)
            return trimmed.hasPrefix("```") ? !open && !trimmed.dropFirst(3).contains("```") : open
        }
    }

    /// The pieces that completed since the last call. O(new text).
    public mutating func accept(snapshot: String) -> [String] {
        // Text that is not an extension of what was read has been rewritten; nothing of it is said until it grows past what was read.
        let grew = Self.continues(snapshot, seen, through: scanned)
        let extends = grew || Self.continues(snapshot, seen, through: consumed)
        seen = snapshot
        if !extends { rewrites += 1; consume(to: snapshot.utf8.count) }
        else if !grew { rewind() }
        return drain(final: false)
    }

    /// A tool started: an unfinished sentence before it was chatter, and the next text is a new part.
    public mutating func toolStarted() { consume(to: seen.utf8.count) }

    /// The reply ended: whatever is left is said. An unclosed code block stays unread.
    public mutating func finish() -> [String] { drain(final: true) }

    /// The run ended with `reply` as its newest answer. After a steer that is only the text written since, which this stream already holds in full, so only the end is said.
    public mutating func settle(with reply: String) -> [String] {
        let extends = Self.continues(reply, seen, through: consumed)
        return (extends ? accept(snapshot: reply) : []) + finish()
    }

    /// True when `new` starts with the last `window` bytes of `old` before `end`. Comparing only the tail keeps a snapshot O(1) to check.
    private static func continues(_ new: String, _ old: String, through end: Int) -> Bool {
        let (a, b) = (new.utf8, old.utf8)
        guard a.count >= end, b.count >= end else { return false }
        let from = max(0, end - window)
        let (lo, hi) = (a.index(a.startIndex, offsetBy: from), a.index(a.startIndex, offsetBy: end))
        return a[lo..<hi].elementsEqual(b[b.index(b.startIndex, offsetBy: from)..<b.index(b.startIndex, offsetBy: end)])
    }

    private mutating func consume(to offset: Int, atLineStart: Bool = true) {
        consumed = offset
        lineStart = atLineStart
        rewind()
    }

    /// Forgets what was looked at beyond `consumed`, so it is looked at again.
    private mutating func rewind() {
        scanned = consumed
        mark = nil
        inCode = false
        inLabel = false
    }

    private mutating func drain(final: Bool) -> [String] {
        var out: [String] = []
        let total = seen.utf8.count
        while consumed < total {
            let rest = seen[seen.utf8.index(seen.utf8.startIndex, offsetBy: consumed)...]
            let trimmed = rest.prefix(Self.head).prefix { !$0.isNewline }.drop(while: \.isWhitespace)
            let fenced = trimmed.hasPrefix("```")
            let dropping = dropNextLine && !trimmed.isEmpty && !fenced
            let structural = inFence || lineStart && (fenced || Self.isListOrTable(trimmed))
            let skipping = dropping || structural
            guard let cut = nextCut(prose: !skipping) ?? (final ? Cut(end: total, next: total, kind: .line, lineStart: false) : nil) else { break }
            let line = seen[span(consumed, cut.end)]
            if skipping {
                dropNextLine = false
                let opening = line.drop(while: \.isWhitespace)
                if !dropping, opening.hasPrefix("```") {
                    let opened = !inFence
                    inFence = opened && !opening.dropFirst(3).contains("```")
                    if opened, !saidCodeBlock { saidCodeBlock = true; out += add("a code block", from: nil, whole: true) }
                }
            } else {
                if cut.kind == .line { dropNextLine = dropNextLine || SpokenText.endsWithSecretCue(String(line)) }
                out += add(String(line), from: consumed..<cut.end, whole: cut.kind != .fragment)
            }
            consume(to: cut.next, atLineStart: cut.lineStart)
        }
        return out
    }

    private func offset(_ bytes: Int) -> String.Index { seen.utf8.index(seen.utf8.startIndex, offsetBy: bytes) }

    private func span(_ from: Int, _ to: Int) -> Range<String.Index> { offset(from)..<offset(to) }

    /// Where the text from `consumed` next breaks: at a line end, or in prose at a sentence end or a cut in a long one. Nil when more text is needed.
    /// Resumes at `scanned`, so each byte is examined once. Only ASCII bytes are examined, which never occur inside a longer character.
    private mutating func nextCut(prose: Bool) -> Cut? {
        let bytes = seen.utf8
        let total = bytes.count
        let (clauseFrom, cap) = hasSpoken ? (Self.clauseFrom, Self.cap) : (Self.firstClauseFrom, Self.firstCap)
        var i = scanned
        var index = offset(i)
        while i < total {
            let byte = bytes[index]
            if byte == 10 { return Cut(end: i, next: i + 1, kind: .line, lineStart: true) }
            if prose {
                switch byte {
                case 32, 9, 13:
                    let pending = mark
                    mark = nil
                    var kind: Cut.Kind?
                    switch pending {
                    case .stop(let dot)?:
                        switch verdict(forStopAt: dot, spaceAt: i) {
                        case .yes: kind = .sentence
                        case .no: break
                        case .wait: scanned = i; mark = pending; return nil
                        }
                    case .clause(let at)?:
                        if i - consumed >= clauseFrom, !inCode, !inLabel, !endsWithSecretCue(through: at) { kind = .fragment }
                    case nil: break
                    }
                    if kind == nil, i - consumed >= cap, !inCode, !inLabel { kind = .fragment }
                    if let kind { return Cut(end: i, next: i + 1, kind: kind, lineStart: false) }
                case 46, 33, 63: mark = .stop(at: i)
                case 44, 59, 58: mark = .clause(at: i)
                case 34, 39, 41, 42, 95: break
                case 93: inLabel = false
                case 96: inCode.toggle(); mark = nil
                case 91: inLabel = !inCode; mark = nil
                default: mark = nil
                }
            }
            i += 1
            bytes.formIndex(after: &index)
        }
        scanned = total
        return nil
    }

    /// A full stop is not the end of a sentence after a title, an initial or a Latin abbreviation, and an abbreviation that may end one ("etc.", "p.m.") is not when a lower case word follows.
    private func verdict(forStopAt dot: Int, spaceAt space: Int) -> Verdict {
        let bytes = seen.utf8
        guard bytes[offset(dot)] == 46 else { return .yes }
        var start = dot
        while start > consumed, dot - start < 12, Self.isTokenByte(bytes[offset(start - 1)]) { start -= 1 }
        let token = String(decoding: bytes[offset(start)..<offset(dot)], as: UTF8.self)
        if Self.titles.contains(token.lowercased()) || token.count == 1 && token.first!.isUppercase { return .no }
        guard Self.mayEnd.contains(token.lowercased()) else { return .yes }
        var next = space
        while next < bytes.count, [32, 9, 13].contains(bytes[offset(next)]) { next += 1 }
        guard next < bytes.count else { return .wait }
        return (97...122).contains(bytes[offset(next)]) ? .no : .yes
    }

    private func endsWithSecretCue(through colon: Int) -> Bool {
        seen.utf8[offset(colon)] == 58 && SpokenText.endsWithSecretCue(String(seen[span(consumed, colon + 1)]))
    }

    private static let titles: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "fig", "e.g", "i.e", "cf", "approx", "dept", "est", "vol", "rev", "gen", "gov", "sen", "mt"]
    private static let mayEnd: Set<String> = ["etc", "a.m", "p.m", "u.s", "u.k", "inc", "ltd", "co", "corp"]

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 46
    }

    private mutating func add(_ raw: String, from source: Range<Int>?, whole: Bool) -> [String] {
        guard let sentence = SpokenText.aloud(raw) else { return [] }
        if !whole { continuations += 1 }
        return fit([(sentence, source)])
    }

    /// Spends the budget. The first piece over it ends the reply with a pointer to the screen.
    private mutating func fit(_ candidates: [(text: String, source: Range<Int>?)]) -> [String] {
        var out: [String] = []
        for candidate in candidates where !exhausted {
            let (text, cut) = said == 0 ? SpokenText.clip(candidate.text, to: budget) : (candidate.text, false)
            guard said + text.count <= budget, sentences - continuations < maxSentences else { exhausted = true; out.append(Self.tail); sources.append(nil); break }
            out.append(text)
            sources.append(candidate.source)
            said += text.count
            sentences += 1
            if cut { exhausted = true; out.append(Self.tail); sources.append(nil) }
        }
        return out
    }

    private static func isListOrTable(_ line: Substring) -> Bool {
        if line.first == "|" { return true }
        let marker = line.prefix { !$0.isWhitespace }
        guard line.dropFirst(marker.count).first?.isWhitespace == true else { return false }
        return ["-", "*", "+"].contains(marker) || marker.count > 1 && ".)".contains(marker.last!) && marker.dropLast().allSatisfy(\.isNumber)
    }
}

/// Tells whether text is in a language the natural voice cannot say, which is anything but English.
/// It judges whole replies, never lines: a short line is too little to tell, so only text with enough letters can be foreign, and then only when one other language clearly wins and English is nearly ruled out.
/// Names and quotes in another language inside an English reply leave English likely, so that reply is still said.
public enum SpokenLanguage {
    /// Letters the text needs before it can be judged foreign.
    public static let minLetters = 30
    /// Probability the leading language needs when it is not English.
    static let confidence = 0.8
    /// The most probability English may keep for the text to be foreign.
    static let englishCeiling = 0.1
    /// Characters from the start of the text that are looked at, which bounds the cost of a long reply.
    static let sample = 600

    /// O(`sample`).
    public static func isForeign(_ text: String) -> Bool {
        let head = text.prefix(sample)
        guard head.lazy.filter(\.isLetter).prefix(minLetters).count == minLetters else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(head))
        let guesses = recognizer.languageHypotheses(withMaximum: 3)
        guard let lead = guesses.max(by: { $0.value < $1.value }), lead.key != .english else { return false }
        return lead.value >= confidence && (guesses[.english] ?? 0) <= englishCeiling
    }
}
