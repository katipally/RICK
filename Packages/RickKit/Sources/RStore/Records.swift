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
        case idle, topicShift = "topic_shift", manual, shutdown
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
        source: String = "notch"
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
    /// False for rows replaced by a compaction summary — kept, never deleted.
    public var active: Bool
    public var kind: String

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
        kind: Kind = .chat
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
    }
}
