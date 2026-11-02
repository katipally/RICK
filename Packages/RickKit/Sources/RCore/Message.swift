import Foundation

/// An image attachment: base64 inline, or a reference to a content-addressed file once stored.
public struct ImageSource: Sendable, Codable, Equatable {
    public var mediaType: String // "image/png", "image/jpeg", "image/webp"
    public var base64Data: String
    /// File name in the attachment store. Rows saved before the store existed have none and keep their base64.
    public var file: String?

    public init(mediaType: String, base64Data: String = "", file: String? = nil) {
        self.mediaType = mediaType
        self.base64Data = base64Data
        self.file = file
    }

    private enum CodingKeys: String, CodingKey { case mediaType, base64Data, file }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mediaType = try values.decode(String.self, forKey: .mediaType)
        base64Data = try values.decodeIfPresent(String.self, forKey: .base64Data) ?? ""
        file = try values.decodeIfPresent(String.self, forKey: .file)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(mediaType, forKey: .mediaType)
        if file == nil { try values.encode(base64Data, forKey: .base64Data) }
        try values.encodeIfPresent(file, forKey: .file)
    }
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

    /// Plain concatenated text (thinking excluded) — for previews and history rows.
    public var plainText: String {
        content.compactMap {
            if case .text(let t) = $0 { return t }
            return nil
        }.joined()
    }
}
