import Foundation

/// How a follow-up that has come due is answered, and how Rick reads the answer. Rick drafts, the person sends: nothing in a follow-up sends anything.
public enum FollowUpReply {
    public static let marker = "Draft:"
    /// Added to the note a resumed follow-up reads.
    public static let instruction = "Check it now. Never send or post anything yourself. If it has not happened, say so in one short sentence, then end your reply with a line starting \(marker) holding a short message the person could send. If it has happened, say so and add no \(marker) line."

    public struct Parsed: Equatable, Sendable {
        /// The first line of the reply, which says how things stand.
        public var statement: String?
        public var draft: String
        public init(statement: String? = nil, draft: String) { self.statement = statement; self.draft = draft }
    }

    static let draftLimit = 1_000
    private static let waiting = NSRegularExpression.constant(#"(?i)\b(?:wait(?:ing)?\s+(?:for|on)|await(?:ing)?|no\s+(?:reply|response|answer)|(?:hasn't|has not|haven't|have not|yet to)\s+(?:replied|responded|answered|heard|gotten back)|follow(?:ing)?\s+up|get(?:ting)?\s+back\s+to\s+me|hear(?:ing)?\s+back)\b"#)

    /// The last `Draft:` line of a reply and everything after it, with the statement before it. Nil when the reply holds no draft.
    public static func parse(_ reply: String) -> Parsed? {
        let lines = reply.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let at = lines.lastIndex(where: { strip($0).lowercased().hasPrefix(marker.lowercased()) }) else { return nil }
        let first = strip(lines[at]).dropFirst(marker.count)
        let draft = ([String(first)] + lines[(at + 1)...]).joined(separator: "\n").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
        guard !draft.isEmpty else { return nil }
        let statement = lines[..<at].map(strip).first { !$0.isEmpty }
        return Parsed(statement: statement, draft: String(draft.prefix(draftLimit)))
    }

    /// Whether a digest item reads as waiting on someone else, which is what a follow-up can check on. O(length).
    public static func isWaiting(_ text: String) -> Bool { waiting.hasMatch(in: text) }

    private static func strip(_ line: String) -> String {
        line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_#>-"))).replacingOccurrences(of: "**", with: "")
    }
}
