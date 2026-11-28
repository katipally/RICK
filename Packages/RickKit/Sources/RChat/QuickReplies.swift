import Foundation

/// The suggested replies a model may write as the last line of an answer: `[replies: first | second | third]`. Every surface reads the text without that line, and the replies travel on their own.
/// The line is only read as the last line of the text, so brackets anywhere else stay plain text. A line that never closes is dropped, and so are replies that are too long, empty or repeated.
public enum QuickReplies {
    public static let tag = "[replies:"
    public static let maxCount = 3, maxLength = 40

    /// Part of the shared system prompt, so every device gets the same bytes. It sits before a STATUS line because the turn strips that line first, which leaves this one last.
    public static let instruction = "Only when your reply genuinely invites a response, a question or a choice, end it with one line of 2 to 3 short suggested replies the user might tap, written as they would say them and specific to this moment, in the form [replies: first | second | third], before any STATUS line. Each is under \(maxLength) characters with no brackets or bars inside. Otherwise leave the line out, and never mention it."

    /// `text` without its last line when that line is a replies line, or the start of one still arriving (unless `final`), and the replies it held. O(length of the last line).
    public static func split(_ text: String, final: Bool) -> (text: String, replies: [String]) {
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return (text, []) }
        let end = text.index(after: last)
        let start = text[..<end].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let line = text[start..<end]
        guard line.hasPrefix(tag) else { return !final && tag.hasPrefix(line) ? (head(of: text, before: start), []) : (text, []) }
        guard line.hasSuffix("]") else { return (head(of: text, before: start), []) }
        return (head(of: text, before: start), parse(line.dropFirst(tag.count).dropLast()))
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
