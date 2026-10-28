import Foundation
import GRDB
import RChat

/// Stores conversations and splits a session after the configured idle gap.
public actor SessionManager {
    private let database: RickDatabase
    /// Idle gap after which the next message starts a new conversation.
    /// Any send resets the clock; user-configurable in Settings.
    private var idleGap: TimeInterval

    private var sessionID: String?
    private var segmentID: String?
    private var lastActivity: Date = .distantPast

    public init(database: RickDatabase, idleGap: TimeInterval = 30 * 60) {
        self.database = database
        self.idleGap = idleGap
    }

    public func setIdleGap(_ seconds: TimeInterval) { idleGap = max(60, seconds) }

    public struct TurnContext: Sendable {
        public let segmentID: String
        /// True when this turn opened a fresh segment (the previous conversation
        /// closed) — the caller should reset its in-memory transcript.
        public let startedNewSegment: Bool
    }

    /// Returns the segment a new user turn belongs to, splitting if we've been idle.
    public func beginUserTurn(now: Date = .now) async throws -> TurnContext {
        if let segmentID, now.timeIntervalSince(lastActivity) <= idleGap {
            lastActivity = now
            return TurnContext(segmentID: segmentID, startedNewSegment: false)
        }
        if let segmentID {
            try await closeSegment(segmentID, reason: .idle, at: lastActivity)
        }
        let newSegment = try await openSegment(now: now)
        segmentID = newSegment
        lastActivity = now
        return TurnContext(segmentID: newSegment, startedNewSegment: true)
    }

    /// Replies a previous process left mid-stream keep their partial text and steps, marked interrupted.
    public func recoverOrphanedSegments(now: Date = .now) async throws {
        try await database.writer.write { db in
            for var record in try MessageRecord.filter(Column("status") == MessageRecord.Status.streaming.rawValue).fetchAll(db) {
                var reply = Reply(blocks: decodeContent(record.contentJson), end: nil)
                reply.finish(.interrupted)
                record.status = MessageRecord.Status.interrupted.rawValue
                record.contentJson = encodeContent(reply.blocks)
                try record.update(db)
            }
            try db.execute(sql: "UPDATE segment SET ended_at = ?, close_reason = 'shutdown' WHERE ended_at IS NULL", arguments: [now])
        }
    }

    /// Reopens a past conversation as the live segment ("continue from
    /// History"): the current segment closes, the old one becomes active again,
    /// and future sends append to it.
    public func resumeSegment(_ id: String, now: Date = .now) async throws {
        if let segmentID, segmentID != id {
            try await closeSegment(segmentID, reason: .idle, at: now)
        }
        _ = try await database.writer.write { db in
            guard var segment = try Segment.fetchOne(db, key: id) else {
                throw ChatError.invalidRequest("This conversation no longer exists.")
            }
            segment.endedAt = nil
            segment.closeReason = nil
            try segment.update(db)
        }
        segmentID = id
        lastActivity = now
    }

    /// Best-effort close of the live segment on app termination.
    public func closeCurrentSegment(now: Date = .now) async throws {
        guard let segmentID else { return }
        try await closeSegment(segmentID, reason: .shutdown, at: now)
        self.segmentID = nil
    }

    /// User-facing rename in the History tab. An empty title restores the
    /// first-message preview.
    public func rename(segmentID: String, title: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await database.writer.write { db in
            try db.execute(
                sql: "UPDATE segment SET title = ? WHERE id = ?",
                arguments: [trimmed.isEmpty ? nil : trimmed, segmentID]
            )
        }
    }

    /// User-facing delete in the History tab: removes the conversation and its
    /// messages. Deleting the live conversation starts a fresh one on next send.
    public func deleteSegment(_ id: String) async throws {
        _ = try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM message WHERE segment_id = ?", arguments: [id])
            try Segment.deleteOne(db, key: id)
        }
        if segmentID == id {
            segmentID = nil
            lastActivity = .distantPast
        }
    }

    private func openSegment(now: Date) async throws -> String {
        let sid: String
        if let sessionID {
            sid = sessionID
        } else {
            let session = Session(createdAt: now)
            try await database.writer.write { db in try session.insert(db) }
            sessionID = session.id
            sid = session.id
        }
        let segment = Segment(sessionId: sid, startedAt: now)
        try await database.writer.write { db in try segment.insert(db) }
        return segment.id
    }

    private func closeSegment(_ id: String, reason: Segment.CloseReason, at: Date) async throws {
        try await database.writer.write { db in
            if var segment = try Segment.fetchOne(db, key: id) {
                segment.endedAt = at
                segment.closeReason = reason.rawValue
                try segment.update(db)
            }
        }
    }

    @discardableResult
    public func append(role: MessageRole, content: [ContentBlock], status: MessageRecord.Status,
                runId: String? = nil, model: String? = nil, provider: String? = nil,
                usage: Usage? = nil, kind: MessageRecord.Kind = .chat, now: Date = .now) async throws -> String {
        guard let segmentID else { throw ChatError.invalidRequest("no active segment") }
        let json = encodeContent(content)
        let id = UUID().uuidString
        try await database.writer.write { db in
            let maxSeq = try Int.fetchOne(db, sql:
                "SELECT COALESCE(MAX(seq), -1) FROM message WHERE segment_id = ?", arguments: [segmentID]) ?? -1
            let record = MessageRecord(
                id: id, segmentId: segmentID, seq: maxSeq + 1,
                role: MessageRecord.Role(rawValue: role.rawValue) ?? .assistant,
                status: status, contentJson: json,
                runId: runId, model: model, provider: provider,
                inputTokens: usage?.inputTokens, outputTokens: usage?.outputTokens, createdAt: now,
                kind: kind
            )
            try record.insert(db)
        }
        lastActivity = now
        return id
    }

    public func updateStatus(messageID: String, status: MessageRecord.Status, content: [ContentBlock]? = nil) async throws {
        _ = try await database.writer.write { db in
            guard var record = try MessageRecord.fetchOne(db, key: messageID) else { return }
            record.status = status.rawValue
            if let content { record.contentJson = encodeContentStatic(content) }
            try record.update(db)
        }
    }

    public func deactivateMessage(_ id: String) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE message SET active = 0 WHERE id = ?", arguments: [id])
        }
    }

    // MARK: - History

    public struct SegmentSummary: Sendable, Identifiable {
        public let id: String
        public let startedAt: Date
        public let title: String?
        public let preview: String
        public let messageCount: Int
    }

    public func recentSegments(limit: Int = 40) async -> [SegmentSummary] {
        (try? await database.reader.read { db -> [SegmentSummary] in
            let segments = try Segment.order(Column("started_at").desc).limit(limit).fetchAll(db)
            return try segments.map { seg in
                let msgs = try MessageRecord
                    .filter(Column("segment_id") == seg.id)
                    .filter(Column("active") == true)
                    .order(Column("seq"))
                    .fetchAll(db)
                let firstUser = msgs.first { $0.role == MessageRole.user.rawValue }
                let preview = firstUser.map { Self.previewText($0.contentJson) } ?? ""
                return SegmentSummary(
                    id: seg.id, startedAt: seg.startedAt, title: seg.title,
                    preview: preview, messageCount: msgs.count
                )
            }
        }) ?? []
    }

    public struct StoredMessage: Sendable, Identifiable {
        public let id: String
        public let role: MessageRole
        public let content: [ContentBlock]
        public let status: MessageRecord.Status
        public let createdAt: Date
        public let kind: String

        public var reply: Reply {
            let failure = content.compactMap { if case .failure(let message) = $0 { message } else { nil } }.first
            if status == .error, failure == nil {
                // Failed replies saved before failures became a block hold the message as their text.
                let message = Reply(blocks: content, end: nil).text
                return Reply(blocks: [], end: .failed(message.isEmpty ? "The previous reply failed. Try again or start a new conversation." : message))
            }
            return Reply(blocks: content, end: ReplyEnd(status: status, failure: failure))
        }

        public var transcriptMessage: NeutralMessage? { RStore.transcriptMessage(role: role, content: content, status: status) }
    }

    public func messages(inSegment id: String) async -> [StoredMessage] {
        (try? await database.reader.read { db -> [StoredMessage] in
            let records = try MessageRecord
                .filter(Column("segment_id") == id)
                .filter(Column("active") == true)
                .order(Column("seq"))
                .fetchAll(db)
            return records.map(Self.stored)
        }) ?? []
    }

    private static func stored(_ r: MessageRecord) -> StoredMessage {
        StoredMessage(
            id: r.id,
            role: MessageRole(rawValue: r.role) ?? .assistant,
            content: decodeContent(r.contentJson),
            status: MessageRecord.Status(rawValue: r.status) ?? .complete,
            createdAt: r.createdAt,
            kind: r.kind
        )
    }

    private static func previewText(_ json: String) -> String {
        plainText(json).prefix(80).description
    }
}

public extension MessageRecord.Status {
    init(_ end: ReplyEnd?) {
        self = switch end {
        case nil: .streaming
        case .complete: .complete
        case .stopped: .aborted
        case .interrupted: .interrupted
        case .cutOff: .truncated
        case .failed: .error
        }
    }
}

extension ReplyEnd {
    init?(status: MessageRecord.Status, failure: String?) {
        switch status {
        case .streaming: return nil
        case .complete: self = .complete
        case .aborted: self = .stopped
        case .interrupted: self = .interrupted
        case .truncated: self = .cutOff
        case .error: self = .failed(failure ?? "")
        }
    }
}

/// What the model sees of a stored message. A stopped or interrupted reply counts
/// because the user saw it; failed and empty replies do not.
public func transcriptMessage(role: MessageRole, content: [ContentBlock], status: MessageRecord.Status) -> NeutralMessage? {
    guard status != .error, status != .streaming else { return nil }
    guard role == .assistant else { return content.isEmpty ? nil : NeutralMessage(role: role, content: content) }
    let text = Reply(blocks: content, end: nil).text
    return text.isEmpty ? nil : .assistant(text)
}

// Content (de)serialization — kept free-standing so both actor and helpers share it.

func encodeContent(_ content: [ContentBlock]) -> String {
    encodeContentStatic(content)
}

func encodeContentStatic(_ content: [ContentBlock]) -> String {
    guard let data = try? JSONEncoder().encode(content) else { return "[]" }
    return String(decoding: data, as: UTF8.self)
}

func decodeContent(_ json: String) -> [ContentBlock] {
    guard let data = json.data(using: .utf8),
          let blocks = try? JSONDecoder().decode([ContentBlock].self, from: data) else { return [] }
    return blocks
}

/// All prose in a stored message's content JSON, flattened. The one place
/// that decides which block kinds count as text — previews, extraction, and
/// bootstrap must all see the same words.
func plainText(_ json: String) -> String {
    decodeContent(json)
        .compactMap { if case .text(let t) = $0 { t } else { nil } }
        .joined()
}
