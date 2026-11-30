import Foundation

/// The suggested replies a model may write as the last line of an answer: `[replies: first | second | third]`. Every surface reads the text without that line, and the replies travel on their own.
/// The line is only read as the last line of the text, or as the end of it, so brackets anywhere else stay plain text. A line that never closes is dropped, and so are replies that are too long, empty or repeated.
/// A model that forgets the tag may end with a bare `[first | second]`; that is read the same way when it closes the text with at least 2 valid options.
public enum QuickReplies {
    public static let tag = "[replies:"
    public static let maxCount = 3, maxLength = 40
    private static let pendingLimit = maxCount * (maxLength + 3) + 2

    private static let ask = "Only when your reply genuinely invites a response, a question or a choice, end it with one line of 2 to 3 short suggested replies the user might tap, written as they would say them and specific to this moment, in the form [replies: first | second | third]"
    private static let limits = "Each is under \(maxLength) characters with no brackets or bars inside. The line must start with \"[replies:\", as in [replies: Yes, do it | Not now]; a bare [Yes | No] is wrong. Otherwise leave the line out, and never mention it."

    /// Part of the shared system prompt, so every device gets the same bytes. It sits before a STATUS line because the turn strips that line first, which leaves this one last.
    public static let instruction = "\(ask), before any STATUS line. \(limits)"

    /// For the chat-only prompt, which has no STATUS line to sit before.
    public static let chatInstruction = "\(ask). \(limits)"

    /// `text` without its last line when that line is a replies line, or the start of one still arriving (unless `final`), and the replies it held. O(length of the last line).
    public static func split(_ text: String, final: Bool) -> (text: String, replies: [String]) {
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return (text, []) }
        let end = text.index(after: last)
        let start = text[..<end].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let line = text[start..<end]
        guard line.hasPrefix(tag) else { return inline(text, line: start..<end, final: final) }
        guard line.hasSuffix("]") else { return (head(of: text, before: start), []) }
        return (head(of: text, before: start), parse(line.dropFirst(tag.count).dropLast()))
    }

    /// Some models write the replies after the last sentence instead of on a line of their own. It counts only when it is the tail of the last line and ends the text, so a bracket in the middle of a sentence stays text. An unclosed tag at the end is dropped, and an unclosed short bracket is held back while streaming.
    private static func inline(_ text: String, line: Range<String.Index>, final: Bool) -> (text: String, replies: [String]) {
        guard let open = text[line].lastIndex(of: "["), open == line.lowerBound || text[text.index(before: open)].isWhitespace else { return (text, []) }
        let tail = text[open..<line.upperBound]
        if tail.hasSuffix("]") {
            if tail.hasPrefix(tag) { return (head(of: text, before: open), parse(tail.dropFirst(tag.count).dropLast())) }
            guard let replies = untagged(tail.dropFirst().dropLast()) else { return (text, []) }
            return (head(of: text, before: open), replies)
        }
        let pending = tail.hasPrefix(tag) || (!final && tail.prefix(pendingLimit + 1).count <= pendingLimit)
        return pending && !tail.contains("]") ? (head(of: text, before: open), []) : (text, [])
    }

    /// The options of a bare `[a | b]` that ends the text, or nil unless there are at least 2 and every one is usable.
    private static func untagged(_ body: Substring) -> [String]? {
        let options = body.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard options.count >= 2, options.allSatisfy({ clean([$0]).count == 1 }) else { return nil }
        let replies = clean(options)
        return replies.count >= 2 ? replies : nil
    }

    static func parse(_ body: Substring) -> [String] { clean(body.split(separator: "|").map(String.init)) }

    /// At most `maxCount` of `candidates`, trimmed, without any that is empty, too long, bracketed, on several lines or a repeat of an earlier one.
    public static func clean(_ candidates: [String]) -> [String] {
        var seen: Set<String> = []
        let replies = candidates.map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            !$0.isEmpty && $0.count <= maxLength && !$0.contains(where: \.isNewline) && !$0.contains("[") && !$0.contains("]") && seen.insert($0.lowercased()).inserted
        }
        return Array(replies.prefix(maxCount))
    }

    private static func head(of text: String, before start: String.Index) -> String {
        var head = text[..<start]
        while let last = head.last, last.isWhitespace { head.removeLast() }
        return String(head)
    }
}
