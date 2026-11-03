import Foundation
import RHome

/// What a person said to a read-back. Approval needs the whole utterance to be an approving phrase, after leading filler (um, so, well) and hedges (okay, sure, fine), which never decide on their own.
/// "yes, delete everything" and "yes no" are unclear. A refusal only needs to start the utterance, because a wrong "no" costs a repeat and a wrong "yes" costs an action.
public enum SpokenAnswer: Equatable, Sendable {
    case confirm, deny, unclear

    private static let skipped: Set<String> = ["um", "uh", "er", "so", "well", "hmm", "okay", "ok", "sure", "fine"]
    private static let approving: Set<String> = ["confirm", "yes", "yeah", "yep", "yup", "allow", "approve", "approved", "go ahead", "do it", "yes please", "please do"]
    private static let denyingWords: Set<String> = ["no", "nope", "don't", "dont", "stop", "deny", "cancel", "never"]
    private static let denyingPhrases = ["do not", "skip it"]

    public init(heard: String) {
        let words = heard.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init).drop(while: Self.skipped.contains)
        let said = words.joined(separator: " ")
        if Self.approving.contains(said) { self = .confirm }
        else if words.first.map(Self.denyingWords.contains) == true || Self.denyingPhrases.contains(where: { said == $0 || said.hasPrefix($0 + " ") }) { self = .deny }
        else { self = .unclear }
    }
}

/// A message that only says to stop. Only a whole utterance that is exactly a stop phrase stops the run; "stop the music" or "no" is a new instruction.
public enum SpokenStop {
    private static let phrases: Set<String> = ["stop", "cancel", "stop it", "never mind", "nevermind", "abort"]

    public static func matches(_ heard: String) -> Bool {
        var said = heard.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = said.last, last.isPunctuation || last.isWhitespace { said.removeLast() }
        return phrases.contains(said)
    }
}

/// Rewrites text for the ear: no secrets, no full paths, no web addresses beyond the host, no markup, and a bounded length.
public enum SpokenText {
    public struct Line: Equatable, Sendable {
        public var text: String
        /// False when something was hidden or cut, so what was heard is not everything that will happen.
        public var complete: Bool
    }

    private static let url = try! NSRegularExpression(pattern: #"https?://[^\s'"<>)\]]+"#)
    private static let path = try! NSRegularExpression(pattern: #"(?<![\w.])(?:~|\.{1,2})?(?:/[^/\s'"`,;)\]]+)+/?"#)
    private static let relativePath = try! NSRegularExpression(pattern: #"(?<![\w.~/])(?:[\w.-]+/)+[\w.-]*\w\.[A-Za-z]\w{0,7}\b"#)
    private static let link = try! NSRegularExpression(pattern: #"\[([^\]]*)\]\([^)]*\)"#)
    private static let fence = try! NSRegularExpression(pattern: #"```.*?(?:```|\z)"#, options: [.dotMatchesLineSeparators])
    private static let inlineCode = try! NSRegularExpression(pattern: #"`[^`\n]*`"#)
    private static let secretCue = try! NSRegularExpression(pattern: #"(?i)\b(?:pass(?:word|code|phrase|wd)?|pwd|secret|token|api[ _\-]?key|private[ _\-]?key|credentials?|pin|cvv|ssn)\b[*_`]*\s*(?:(?:is|are|was)\s*)?[*_`]*:[*_`\s]*$"#)
    private static let marks = try! NSRegularExpression(pattern: #"(?m)^\s*(?:[-*+>]|#{1,6}|\d+\.)\s+|[`*_]{1,3}"#)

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
    /// A routine's prompt will run later on its own, and nothing to read is nothing to approve, so neither is approved by voice. It never says a secret or a full path.
    public static func readBack(tool: String, action: String, summary: String, key: String, limit: Int = 240, home: String = NSHomeDirectory()) -> Line {
        let lines = (summary.components(separatedBy: "\n\n").first ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let parts = lines.map { speakable($0, home: home) }
        let verbatim = lines.first?.hasSuffix(":") == true && lines.count > 2
        let spoken = Line(text: parts.reduce("") { $0.isEmpty ? $1.text : $0 + ($0.hasSuffix(":") ? " " : ". ") + $1.text },
                          complete: !lines.isEmpty && parts.allSatisfy(\.complete) && !verbatim && lines.last?.hasSuffix("…") != true && tool != "routines" && !(tool == "claude" && action == "edit"))
        let clipped = clip(spoken.text, to: limit)
        let body = clipped.text.trimmingCharacters(in: CharacterSet(charactersIn: ".:; "))
        guard spoken.complete, !clipped.cut else {
            return Line(text: "\(body.isEmpty ? "" : body + ", and more. ")I cannot read all of this aloud, so check the screen. Hold \(key) and say deny to stop it.", complete: false)
        }
        return Line(text: "\(body). Hold \(key) and say confirm, or say deny.", complete: true)
    }

    /// True when `line` ends by announcing a secret ("Your password is:"), so the value on the next line must not be said.
    static func endsWithSecretCue(_ line: String) -> Bool {
        secretCue.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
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
/// Code blocks, lists and tables are skipped and stay on screen. The first sentence of a text part is held back, because it is usually "Let me check..." before a tool;
/// the tool dropping it, a second sentence, the end of the reply or `holdFor` passing releases it. At most `budget` characters and `maxSentences` are said per reply.
public struct SpokenStream: Sendable {
    public static let holdFor = Duration.milliseconds(900)
    public static let tail = "The rest is on screen."

    private let budget: Int
    private let maxSentences: Int
    private var seen = ""
    /// How many utf8 bytes of `seen` are done with: said, held, skipped or dropped.
    private var consumed = 0
    private var inFence = false
    /// The line before was a secret cue such as "Your password is:", so the value on this one is dropped unread.
    private var dropNextLine = false
    private var saidCodeBlock = false
    private var partSentences = 0
    private var held: [String] = []
    private var heldAt: ContinuousClock.Instant?
    private var said = 0
    private var sentences = 0
    private var exhausted = false

    public init(budget: Int = 700, maxSentences: Int = 6) { self.budget = budget; self.maxSentences = maxSentences }

    /// True once anything of this reply was handed out to be said.
    public var hasSpoken: Bool { sentences > 0 }

    /// Marks text that was on screen before this reply was spoken, so joining a reply part way never re-reads it.
    public mutating func skip(_ snapshot: String) {
        seen = snapshot; consumed = snapshot.utf8.count
        inFence = snapshot.split(whereSeparator: \.isNewline).reduce(false) { open, line in
            let trimmed = line.drop(while: \.isWhitespace)
            return trimmed.hasPrefix("```") ? !open && !trimmed.dropFirst(3).contains("```") : open
        }
    }

    /// The sentences that completed since the last call. O(new text), plus a prefix check of the text already read.
    public mutating func accept(snapshot: String, at now: ContinuousClock.Instant = .now) -> [String] {
        // Text that is not an extension of what was read has been rewritten; nothing of it is said until it grows past what was read.
        let extends = snapshot.utf8.starts(with: seen.utf8.prefix(consumed))
        seen = snapshot
        if !extends { consumed = snapshot.utf8.count }
        return drain(final: false, at: now) + release(at: now)
    }

    /// A tool started: what was held and any unfinished sentence before it was chatter, and the next text is a new part.
    public mutating func toolStarted() {
        held = []
        heldAt = nil
        consumed = seen.utf8.count
        partSentences = 0
    }

    /// The held sentence once `holdFor` has passed without a tool starting.
    public mutating func release(at now: ContinuousClock.Instant = .now) -> [String] {
        guard let heldAt, now - heldAt >= Self.holdFor else { return [] }
        return flushHeld()
    }

    /// The reply ended: whatever is left, held or unfinished, is said. An unclosed code block stays unread.
    public mutating func finish() -> [String] { drain(final: true, at: .now) + flushHeld() }

    /// The run ended with `reply` as its newest answer. After a steer that is only the text written since, which this stream already holds in full, so only the end is said.
    public mutating func settle(with reply: String, at now: ContinuousClock.Instant = .now) -> [String] {
        let extends = reply.utf8.starts(with: seen.utf8.prefix(consumed))
        return (extends ? accept(snapshot: reply, at: now) : []) + finish()
    }

    private mutating func flushHeld() -> [String] {
        defer { held = []; heldAt = nil }
        return fit(held)
    }

    private mutating func drain(final: Bool, at now: ContinuousClock.Instant) -> [String] {
        var out: [String] = []
        while consumed < seen.utf8.count {
            let rest = seen[seen.utf8.index(seen.utf8.startIndex, offsetBy: consumed)...]
            let lineEnd = rest.firstIndex(where: \.isNewline)
            let line = lineEnd.map { rest[..<$0] } ?? rest
            let trimmed = line.drop(while: \.isWhitespace)
            if dropNextLine, !trimmed.isEmpty, !trimmed.hasPrefix("```") {
                guard lineEnd != nil || final else { break }
                dropNextLine = false
                consumed = lineEnd.map { seen.utf8.distance(from: seen.startIndex, to: seen.index(after: $0)) } ?? seen.utf8.count
            } else if inFence || trimmed.hasPrefix("```") || Self.isListOrTable(trimmed) {
                guard lineEnd != nil || final else { break }
                dropNextLine = false
                if trimmed.hasPrefix("```") {
                    let opened = !inFence
                    inFence = opened && !trimmed.dropFirst(3).contains("```")
                    if opened, !saidCodeBlock { saidCodeBlock = true; out += add("a code block", at: now) }
                }
                consumed = lineEnd.map { seen.utf8.distance(from: seen.startIndex, to: seen.index(after: $0)) } ?? seen.utf8.count
            } else if let end = Self.sentenceEnd(in: line) {
                out += add(String(line[..<end]), at: now)
                consumed = seen.utf8.distance(from: seen.startIndex, to: seen.index(after: end))
            } else if lineEnd != nil || final {
                dropNextLine = dropNextLine || SpokenText.endsWithSecretCue(String(line))
                out += add(String(line), at: now)
                consumed = lineEnd.map { seen.utf8.distance(from: seen.startIndex, to: seen.index(after: $0)) } ?? seen.utf8.count
            } else { break }
        }
        return out
    }

    /// The first sentence of a part waits for a second; after that each one goes out as it completes.
    private mutating func add(_ raw: String, at now: ContinuousClock.Instant) -> [String] {
        guard let sentence = SpokenText.aloud(raw) else { return [] }
        partSentences += 1
        if partSentences == 1 { held = [sentence]; heldAt = now; return [] }
        defer { held = []; heldAt = nil }
        return fit(held + [sentence])
    }

    /// Spends the budget. The first sentence over it ends the reply with a pointer to the screen.
    private mutating func fit(_ candidates: [String]) -> [String] {
        var out: [String] = []
        for candidate in candidates where !exhausted {
            let (text, cut) = said == 0 ? SpokenText.clip(candidate, to: budget) : (candidate, false)
            guard said + text.count <= budget, sentences < maxSentences else { exhausted = true; out.append(Self.tail); break }
            out.append(text)
            said += text.count
            sentences += 1
            if cut { exhausted = true; out.append(Self.tail) }
        }
        return out
    }

    private static func isListOrTable(_ line: Substring) -> Bool {
        if line.first == "|" { return true }
        let marker = line.prefix { !$0.isWhitespace }
        guard line.dropFirst(marker.count).first?.isWhitespace == true else { return false }
        return ["-", "*", "+"].contains(marker) || marker.count > 1 && ".)".contains(marker.last!) && marker.dropLast().allSatisfy(\.isNumber)
    }

    /// The end of the first sentence in `line`: a `.`, `!` or `?` (and any closing quote or bracket) that is followed by whitespace.
    private static func sentenceEnd(in line: Substring) -> Substring.Index? {
        var i = line.startIndex
        while i < line.endIndex {
            guard ".!?".contains(line[i]) else { i = line.index(after: i); continue }
            var j = line.index(after: i)
            while j < line.endIndex, ".!?\"')]*_".contains(line[j]) { j = line.index(after: j) }
            if j < line.endIndex, line[j].isWhitespace { return j }
            i = j
        }
        return nil
    }
}
