import Foundation

/// Who placed a reaction. A message holds at most one reaction per actor.
public enum ReactionActor: String, Sendable, Codable, CaseIterable, Hashable {
    case rick, user
}

/// The reactions on one message, by actor.
public typealias MessageReactions = [ReactionActor: String]

public enum Reaction {
    /// Longest emoji kept, in scalars: a family emoji joined with zero-width joiners is 11.
    static let maxScalars = 16

    /// The single emoji in `text`, or nil when it is empty, more than one character, or not an emoji (digits and `#` carry the emoji property but are not).
    public static func emoji(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, trimmed.unicodeScalars.count <= maxScalars,
              trimmed.unicodeScalars.contains(where: { $0.properties.isEmoji && $0.value > 0xFF }) else { return nil }
        return trimmed
    }
}

/// The message a reply points at, as the model and the row of the reply read it.
public struct ReplyQuote: Sendable, Equatable {
    public static let limit = 400

    public var id: String
    /// What the quoted message said, cut to `limit` characters.
    public var text: String
    /// The quoted message was Rick's or a tool's, so the model must not read it as the person's words.
    public var fromRick: Bool

    public init(id: String, text: String, fromRick: Bool) { (self.id, self.text, self.fromRick) = (id, text, fromRick) }

    public init(id: String, role: MessageRole, content: [ContentBlock]) {
        let words = content.compactMap { block -> String? in
            if case .text(let text) = block, !text.hasPrefix(AttachedFile.marker) { return text }
            return nil
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = words.count > Self.limit ? String(words.prefix(Self.limit)) + "…" : words
        self.init(id: id, text: cut.isEmpty ? "(a picture or file)" : cut, fromRick: role != .user)
    }

    /// Goes before the person's own text in the message the model reads.
    public var block: ContentBlock {
        .text(fromRick ? QuotedText.marker + "In reply to your earlier message:\n" + text : "In reply to their earlier message:\n" + text)
    }
}
