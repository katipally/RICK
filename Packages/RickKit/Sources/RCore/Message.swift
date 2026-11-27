import Foundation

/// An image attachment: base64 inline, or a reference to a content-addressed file once stored.
public struct ImageSource: Sendable, Codable, Equatable {
    public var mediaType: String // "image/png", "image/jpeg", "image/webp"
    public var base64Data: String
    /// File name in the attachment store. Rows saved before the store existed have none and keep their base64.
    public var file: String?
    /// What the person called it when attaching, shown on its chip. Rows saved before chips existed have none.
    public var name: String?

    public init(mediaType: String, base64Data: String = "", file: String? = nil, name: String? = nil) {
        self.mediaType = mediaType
        self.base64Data = base64Data
        self.file = file
        self.name = name
    }

    private enum CodingKeys: String, CodingKey { case mediaType, base64Data, file, name }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mediaType = try values.decode(String.self, forKey: .mediaType)
        base64Data = try values.decodeIfPresent(String.self, forKey: .base64Data) ?? ""
        file = try values.decodeIfPresent(String.self, forKey: .file)
        name = try values.decodeIfPresent(String.self, forKey: .name)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(mediaType, forKey: .mediaType)
        if file == nil { try values.encode(base64Data, forKey: .base64Data) }
        try values.encodeIfPresent(file, forKey: .file)
        try values.encodeIfPresent(name, forKey: .name)
    }
}

/// A chip the person placed in a message: an app, skill, file, person, photo or window. It sits among the text blocks in the order typed.
public struct Mention: Sendable, Codable, Hashable {
    public enum Kind: String, Codable, Sendable { case file, app, skill, person, photo, window }
    public var kind: Kind
    /// The chip's label.
    public var name: String
    /// Exactly what the model reads at this position.
    public var text: String

    public init(kind: Kind, name: String, text: String) { (self.kind, self.name, self.text) = (kind, name, text) }
}

/// Persisted conversation content. Thinking is retained for existing history.
/// Rows written before `tool` and `failure` existed still decode unchanged.
public enum ContentBlock: Sendable, Codable, Equatable {
    case text(String)
    case thinking(String, signature: String?)
    case image(ImageSource)
    case tool(ToolStep)
    case failure(String)
    case widget(WidgetCard)
    case mention(Mention)
    case replay(Replay)
}

/// What a reply added to the model's transcript, exactly as the model was sent it, so a later turn replays the same bytes and the provider's prompt cache still matches.
/// A reply saved without one replays from its text and tool steps instead.
public struct Replay: Sendable, Codable, Equatable {
    public struct Call: Sendable, Codable, Equatable {
        /// The provider's own id for the call.
        public var id: String
        public var name: String
        public var arguments: String
        /// Gemini's `thoughtSignature` for this call, which its tool turns need sent back on the same part.
        public var thoughtSignature: String?
        public init(id: String, name: String, arguments: String, thoughtSignature: String? = nil) { (self.id, self.name, self.arguments, self.thoughtSignature) = (id, name, arguments, thoughtSignature) }
    }

    public enum Entry: Sendable, Codable, Equatable {
        case prompt(String)
        /// A provider reads only its own thinking blocks, so `producer` names who wrote it.
        case reasoning(String, signature: String?, producer: String?)
        /// `signature` is the `thoughtSignature` Gemini put on the reply's text.
        case response(String, signature: String? = nil)
        case calls([Call])
        /// A tool's result as it was sent, with secret lines already redacted. `failed` is nil for a success, and the pictures are nil for none.
        case output(id: String, tool: String, text: String, failed: Bool? = nil, pictures: [ImageSource]? = nil)
    }

    public var entries: [Entry]

    /// The metadata key a Gemini `thoughtSignature` travels under in a transcript, on a call or on the reply's text.
    public static let thoughtSignatureKey = "thoughtSignature"

    /// Nil when there is nothing to replay, or a call has no result or a result has no call, which a provider rejects.
    public init?(entries: [Entry]) {
        var open: Set<String> = []
        for entry in entries {
            switch entry {
            case .calls(let calls): open.formUnion(calls.map(\.id))
            case .output(let id, _, _, _, _): guard open.remove(id) != nil else { return nil }
            default: break
            }
        }
        guard open.isEmpty, !entries.isEmpty else { return nil }
        self.entries = entries
    }

    /// Every picture of the tool results, in order.
    public var pictures: [ImageSource] {
        entries.flatMap { entry -> [ImageSource] in
            guard case .output(_, _, _, _, let pictures?) = entry else { return [] }
            return pictures
        }
    }

    /// The replay with each picture changed by `change`, or nil when `change` gives none back for one, since a result without its picture is not what was sent.
    public func mappingPictures(_ change: (ImageSource) throws -> ImageSource?) rethrows -> Replay? {
        var mapped = self
        for index in entries.indices {
            guard case .output(let id, let tool, let text, let failed, let pictures?) = entries[index] else { continue }
            var changed: [ImageSource] = []
            for picture in pictures {
                guard let next = try change(picture) else { return nil }
                changed.append(next)
            }
            mapped.entries[index] = .output(id: id, tool: tool, text: text, failed: failed, pictures: changed)
        }
        return mapped
    }
}

/// A text file in a message is a text block that starts with its name: `Attached file: NAME\nBODY`.
public enum AttachedFile {
    public static let marker = "Attached file: "

    public static func block(name: String, text: String) -> String { "\(marker)\(name)\n\(text)" }

    /// Splits at the first line break; a block without one has an empty body.
    public static func split(_ block: String) -> (name: String, text: String)? {
        guard block.hasPrefix(marker) else { return nil }
        let rest = block.dropFirst(marker.count)
        guard let end = rest.firstIndex(of: "\n") else { return (String(rest), "") }
        return (String(rest[..<end]), String(rest[rest.index(after: end)...]))
    }
}

/// Text that sits in a user message although the person did not type it there: Rick's lines carried into a side chat, a model's steer into a task, a task's brief in an agent's thread.
/// Text that holds `marker` is never read as the person's words, so an address Rick quoted from a page cannot become one they named.
public enum QuotedText {
    public static let marker = "(Quoted, not typed by the person)\n"
}

extension Array where Element == ContentBlock {
    /// A durable note that a background task ended or asked something, kept in the chat that started it. It is for the person, never the model.
    public var isTaskReport: Bool {
        guard count == 1, case .tool(let step) = self[0] else { return false }
        return step.isTaskReport
    }

    /// What the person wrote or chose, in order: no attached file text and no card data. Mentions count because picking a skill or an app is a request.
    public var typedWords: String {
        compactMap {
            switch $0 {
            case .text(let text): text.hasPrefix(AttachedFile.marker) || text.contains(QuotedText.marker) ? nil : WidgetCard.typedWords(text)
            case .mention(let mention): mention.text
            default: nil
            }
        }.joined(separator: "\n")
    }
}

public enum MessageRole: String, Sendable, Codable {
    case user, assistant, system, tool
}

/// A single conversational turn in provider-neutral form.
public struct NeutralMessage: Sendable, Codable, Equatable {
    public var role: MessageRole
    public var content: [ContentBlock]
    /// What Rick added to this user message when it was sent, such as the time. It rides with the message each time the conversation
    /// is replayed, so the history a model reads stays byte-identical from turn to turn.
    public var context: String?

    public init(role: MessageRole, content: [ContentBlock]) {
        self.role = role
        self.content = content
    }

    public static func user(_ text: String, images: [ImageSource] = []) -> NeutralMessage {
        NeutralMessage(role: .user, content: [.text(text)] + images.map(ContentBlock.image))
    }

    public static func assistant(_ text: String) -> NeutralMessage {
        NeutralMessage(role: .assistant, content: [.text(text)])
    }

    /// Plain concatenated text (thinking excluded), for previews and history rows.
    public var plainText: String {
        content.compactMap {
            if case .text(let t) = $0 { return t }
            return nil
        }.joined()
    }
}
