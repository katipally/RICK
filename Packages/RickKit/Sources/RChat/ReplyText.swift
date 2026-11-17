import Foundation
import RHome

/// The few checks Rick makes of a model's reply text. Both are narrow on purpose: policy lives in the prompt, and a reply is trusted unless its shape is plainly broken.
enum ReplyText {
    /// A short reply that ENDS on an announced next action ("Let me now check the file"), so a mid-sentence "I will" never counts. O(tail).
    static func announcesNextStep(_ text: String) -> Bool {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reply.count <= RickLimits.Reply.shortReply else { return false }
        return reply.suffix(RickLimits.Reply.tail).contains(#/(?i)\b(?:let me (?:now|go ahead)|i['’]ll (?:now|go ahead)|i will (?:now|go ahead)|now i(?:['’]ll| will)|next[,:] i(?:['’]ll| will| am going to))\b[^.!?\n]{0,100}[.:…]?\s*$/#)
    }

    /// A reply that says the work stopped on something only the user can clear, so a reminder about open steps would only make it repeat itself. O(length).
    static func statesBlock(_ text: String) -> Bool {
        text.lowercased().contains(#/\b(?:captcha|sign(?:ed)?[ -]?in|log(?:ged)?[ -]?in|permission|declined|blocked|needs? you to|need your)\b/#)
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
