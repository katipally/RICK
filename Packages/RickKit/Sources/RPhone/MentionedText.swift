import Foundation
import RCore

/// A message typed with `@name` tokens, and the chips those tokens stand for. The model reads each chip's own text at the token's place, as it does a mention placed on the Mac.
public enum MentionedText {
    public static func token(_ mention: Mention) -> String { "@" + mention.name }

    /// The text blocks and mention blocks in the order typed. A chip whose token was edited out of the text is dropped. O(length x chips).
    public static func blocks(_ text: String, mentions: [Mention]) -> [ContentBlock] {
        var blocks: [ContentBlock] = []
        var rest = Substring(text)
        for mention in mentions {
            guard let found = rest.range(of: token(mention)) else { continue }
            let before = rest[..<found.lowerBound]
            if !before.isEmpty { blocks.append(.text(String(before))) }
            blocks.append(.mention(mention))
            rest = rest[found.upperBound...]
        }
        if !rest.isEmpty { blocks.append(.text(String(rest))) }
        return blocks
    }

    /// The words as one string, each chip as the text the model reads, for a message that joins a reply already running.
    public static func plain(_ text: String, mentions: [Mention]) -> String {
        blocks(text, mentions: mentions).map { block -> String in
            switch block {
            case .text(let words): words
            case .mention(let mention): mention.text
            default: ""
            }
        }.joined()
    }
}
