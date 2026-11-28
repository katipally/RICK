import Foundation
import GRDB

public struct Session: Codable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "session"
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase

    public var id: String
    public var createdAt: Date
    public var archivedAt: Date?

    public init(id: String = UUID().uuidString, createdAt: Date = .now, archivedAt: Date? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.archivedAt = archivedAt
    }
}

public struct Segment: Codable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "segment"
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase

    public enum CloseReason: String, Codable, Sendable {
        case idle, shutdown
    }

    public var id: String
    public var sessionId: String
    public var startedAt: Date
    public var endedAt: Date?
    public var title: String?
    public var summary: String?
    public var closeReason: String?
    /// First user text, and the active messages and newest message time, kept current as messages are appended so the History list never reads messages.
    public var preview: String
    public var messageCount: Int
    public var lastActivityAt: Date
    /// The surface that opened the conversation: `notch`, `voice` or `cli`. Rows from before it was recorded read `notch`.
    public var source: String
    /// The local calendar day (with the day-start hour applied) a main chat belongs to, as `yyyy-MM-dd`. Nil for a side chat and for rows from before days were recorded.
    public var day: String?
    /// A side chat is a topic of its own: not tied to a day and never split on its own.
    public var side: Bool
    /// Short facts the person or Rick pinned to a side chat, which every turn in it reads.
    public var pinnedFacts: [String]
    public var archived: Bool
    /// For a side chat branched from a day chat, that chat's id. Nil for everything else, and for side chats from before it was recorded.
    public var parentId: String?

    public init(
        id: String = UUID().uuidString,
        sessionId: String,
        startedAt: Date = .now,
        endedAt: Date? = nil,
        title: String? = nil,
        summary: String? = nil,
        closeReason: CloseReason? = nil,
        preview: String = "",
        messageCount: Int = 0,
        lastActivityAt: Date? = nil,
        source: String = "notch",
        day: String? = nil,
        side: Bool = false,
        pinnedFacts: [String] = [],
        archived: Bool = false,
        parentId: String? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.title = title
        self.summary = summary
        self.closeReason = closeReason?.rawValue
        self.preview = preview
        self.messageCount = messageCount
        self.lastActivityAt = lastActivityAt ?? startedAt
        self.source = source
        self.day = day
        self.side = side
        self.pinnedFacts = pinnedFacts
        self.archived = archived
        self.parentId = parentId
    }
}

public struct MessageRecord: Codable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "message"
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase

    public enum Role: String, Codable, Sendable { case user, assistant, system, tool }
    public enum Status: String, Codable, Sendable { case streaming, complete, aborted, error, truncated, interrupted, limited }
    public enum Kind: String, Codable, Sendable { case chat, summary }

    public var id: String
    public var segmentId: String
    public var seq: Int
    public var role: String
    public var status: String
    public var contentJson: String
    public var runId: String?
    public var model: String?
    public var provider: String?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var createdAt: Date
    /// False for rows replaced by a compaction summary: kept, never deleted.
    public var active: Bool
    public var kind: String
    /// What Rick added to this user message when it was sent, such as the time, kept so the message replays as the model read it. Nil on rows saved before it was kept.
    public var context: String?
    /// The message this one answers when the person replied to it. Set when the message is made and never changed.
    public var replyToId: String?
    /// The short replies Rick suggested at the end of this answer, as a JSON array of strings. Nil when it suggested none.
    public var quickReplies: String?

    public init(
        id: String = UUID().uuidString,
        segmentId: String,
        seq: Int,
        role: Role,
        status: Status,
        contentJson: String,
        runId: String? = nil,
        model: String? = nil,
        provider: String? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        createdAt: Date = .now,
        active: Bool = true,
        kind: Kind = .chat,
        context: String? = nil,
        replyToId: String? = nil,
        quickReplies: String? = nil
    ) {
        self.id = id
        self.segmentId = segmentId
        self.seq = seq
        self.role = role.rawValue
        self.status = status.rawValue
        self.contentJson = contentJson
        self.runId = runId
        self.model = model
        self.provider = provider
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.createdAt = createdAt
        self.active = active
        self.kind = kind.rawValue
        self.context = context
        self.replyToId = replyToId
        self.quickReplies = quickReplies
    }
}
