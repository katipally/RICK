import Foundation
import RHome

/// The few checks Rick makes of a model's reply text. Both are narrow on purpose: policy lives in the prompt, and a reply is trusted unless its shape is plainly broken.
enum ReplyText {
    /// A reply that stops on a colon or an ellipsis, as one does after announcing what it is about to do. Punctuation, not words, so it holds in any language. O(1).
    static func leavesOpen(_ text: String) -> Bool {
        guard let last = text.last(where: { !$0.isWhitespace }) else { return false }
        return ":\u{FF1A}\u{2026}".contains(last) || text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("...")
    }

    /// A reply split into what the person reads and the status line the model closed it with.
    struct Closing: Equatable {
        var text: String
        var status: TurnOutcome?
    }

    nonisolated(unsafe) private static let statusLine = #/^[\s*_`>]*STATUS\s*:\s*(DONE|COULD_NOT|NEEDS_USER)\b[\s*_`]*(.*?)[\s*_`]*$/#.ignoresCase()

    /// `reply` without its `STATUS: DONE`, `STATUS: COULD_NOT <reason>` or `STATUS: NEEDS_USER <question>` lines, and what they said. Lines that disagree count as a failure.
    /// A reply that is only a status shows its reason or question, so the person is never left with nothing. O(length).
    static func closing(of reply: String) -> Closing {
        var kept: [Substring] = [], stated: [TurnOutcome] = [], kinds = Set<String>()
        for line in reply.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let match = line.wholeMatch(of: statusLine) else { kept.append(line); continue }
            let kind = match.1.uppercased(), detail = String(match.2)
            kinds.insert(kind)
            stated.append(kind == "DONE" ? .done : kind == "COULD_NOT" ? .couldNot(detail) : .needsUser(detail))
        }
        guard let last = stated.last else { return Closing(text: reply, status: nil) }
        let status = kinds.count > 1 ? TurnOutcome.couldNot("The reply stated conflicting outcomes.") : last
        let text = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case .couldNot(let detail), .needsUser(let detail): return Closing(text: text.isEmpty ? detail : text, status: status)
        default: return Closing(text: text, status: status)
        }
    }

    /// `reply` as it shows while it streams: without a closing status line, or the start of one the model is still typing, which `closing` settles once the reply ends. O(last line).
    static func shown(_ reply: String) -> String {
        var head = reply[...]
        while head.last?.isWhitespace == true { head.removeLast() }
        let start = head.lastIndex(where: \.isNewline).map { head.index(after: $0) } ?? head.startIndex
        let line = head[start...].drop { "*_`> \t".contains($0) }.uppercased()
        guard !line.isEmpty, "STATUS:".hasPrefix(line) || line.hasPrefix("STATUS") else { return reply }
        var kept = head[..<start]
        while kept.last?.isWhitespace == true { kept.removeLast() }
        return String(kept)
    }

    /// A reply that says the work stopped on something only the user can clear, so a reminder about open steps would only make it repeat itself. O(length).
    static func statesBlock(_ text: String) -> Bool {
        text.lowercased().contains(#/\b(?:captcha|sign(?:ed)?[ -]?in|log(?:ged)?[ -]?in|permission|declined|blocked|needs? you to|need your)\b/#)
    }

    /// A reply that writes a tool call as text, `ask_user({...})`, or the JSON of a question, instead of making the call. Narrow on purpose: a fenced block, a method call such as `db.find({`
    /// and a tool name in prose never match, and a name counts only when `({` follows it. O(length x tools).
    static func writesToolCall(_ text: String, tools: Set<String>) -> Bool {
        let prose = text.replacing(/```[\s\S]*?```/, with: "")
        let named = tools.isEmpty ? "" : #"(?:^|[^\w.])(?:\#(tools.sorted().map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")))\s*\(\s*\{|"#
        guard let pattern = try? Regex(#"(?m)\#(named)^[ \t]*\{\s*"(?:question|options)"\s*:"#) else { return false }
        return prose.contains(pattern)
    }

    /// A reply that is a collapsed fragment, not a terse answer: a token that opens mid-punctuation ("?warming"). A word is never one, in any script:
    /// "42", "SQLite", "Done.", "π" and "こんにちは" never match.
    static func isFragment(_ text: String) -> Bool {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = reply.first, let last = reply.last, reply.count <= RickLimits.Reply.fragment, !".!?\u{3002}\u{FF01}\u{FF1F}".contains(last) else { return false }
        return ",;:)]}?!".contains(first) && reply.dropFirst().first?.isLetter == true
    }

    /// Whether the reply is a model stuck in a loop: one 60-character window recurs often enough to cover half of it, and its lines are mostly copies of each other,
    /// so a long list of distinct rows that share a prefix is not one. A reply of few lines has no line structure to judge by, so there the recurring window must
    /// also sit in one exact periodic run over that share (as in Hermes repetition_guard.py): a long minified payload repeats a shape with different values and is not one. O(length x window).
    static func isRunaway(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars), window = RickLimits.Reply.repeatWindow
        guard scalars.count >= RickLimits.Reply.repeatFrom else { return false }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let fewLines = lines.count < RickLimits.Reply.repeatCount
        let needed = max(RickLimits.Reply.repeatCount, Int((Double(scalars.count) * RickLimits.Reply.repeatShare / Double(window)).rounded(.up)))
        var seen: [ArraySlice<Unicode.Scalar>: (count: Int, last: Int)] = [:], judged = Set<ArraySlice<Unicode.Scalar>>()
        let repeating = (0...(scalars.count - window)).contains { start in
            let key = scalars[start..<start + window], previous = seen[key]
            seen[key] = ((previous?.count ?? 0) + 1, start)
            guard let previous, previous.count + 1 >= needed else { return false }
            guard fewLines else { return true }
            guard judged.insert(key).inserted else { return false }
            return Double(periodicRun(scalars, from: previous.last, period: start - previous.last)) >= Double(scalars.count) * RickLimits.Reply.repeatShare
        }
        guard repeating else { return false }
        return fewLines || Double(Set(lines).count) <= Double(lines.count) * RickLimits.Reply.distinctLines
    }

    /// How much of `scalars` is one exact run of `period`, grown both ways from a window known to equal its copy `period` later. O(run).
    private static func periodicRun(_ scalars: [Unicode.Scalar], from start: Int, period: Int) -> Int {
        var left = start, right = start + RickLimits.Reply.repeatWindow
        while left > 0, scalars[left - 1] == scalars[left - 1 + period] { left -= 1 }
        while right + period < scalars.count, scalars[right] == scalars[right + period] { right += 1 }
        return right - left + period
    }
}

extension Sequence<String> {
    /// Phrases padded with a space on each side, to search a text held the same way. They match whole words only: "will" is not "willing" and "is now" is not "is nowhere".
    var wholeWords: [String] { map { " \($0) " } }
}
