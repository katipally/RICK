import Foundation
import GRDB
import RChat
import RHome

/// Stores conversations: one main thread that never splits on its own, and the side chats branched from it.
public actor SessionManager {
    private let database: RickDatabase
    /// Where images are kept as files. Without a store they stay inline in the message.
    public nonisolated let attachments: AttachmentStore?
    /// Told after every committed change so the readable copy of the chat follows.
    private let history: HistoryMirror?

    private var sessionID: String?
    private var segmentID: String?
    private var observers: [@Sendable (String) -> Void] = []
    private var remoteObservers: [@Sendable (Set<String>) -> Void] = []

    public init(database: RickDatabase, attachments: AttachmentStore? = nil, history: HistoryMirror? = nil) {
        self.database = database
        self.attachments = attachments
        self.history = history
    }

    /// Follows the system time zone without building a calendar on every call.
    private static let calendar = Calendar.autoupdatingCurrent

    private func dayKey(_ date: Date) -> String {
        let parts = Self.calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public struct TurnContext: Sendable {
        public let segmentID: String
        /// True when this turn opened a fresh segment, the caller should reset its in-memory transcript.
        public let startedNewSegment: Bool
    }

    /// Returns the segment a new user turn belongs to: the live one, else the main thread, which is made when there is none. A segment this opens records `source` as the surface that opened it.
    public func beginUserTurn(source: String = "notch", now: Date = .now) async throws -> TurnContext {
        if let segmentID { return TurnContext(segmentID: segmentID, startedNewSegment: false) }
        if let thread = try await reopenMainThread() {
            segmentID = thread
            return TurnContext(segmentID: thread, startedNewSegment: false)
        }
        let created = try await openSegment(source: source, day: dayKey(now), now: now)
        segmentID = created
        return TurnContext(segmentID: created, startedNewSegment: true)
    }

    /// The main thread is the newest main chat a person had. O(log S) on `segment_day`.
    private static let mainThreadSQL = "SELECT id, session_id FROM segment WHERE day IS NOT NULL AND side = 0 AND \(manual) ORDER BY day DESC, started_at DESC LIMIT 1"

    /// What the chat switcher, its search, Spotlight and Shortcuts cover: the main thread and the side chats.
    private static let inSwitcher = "(side = 1 OR id = (SELECT id FROM (\(mainThreadSQL))))"

    /// The main thread's summary, by the same definition the purge, results and the switcher use. Nil when there is none.
    public func mainChat() async -> SegmentSummary? {
        try? await database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT \(Self.summaryColumns) FROM segment WHERE id = (SELECT id FROM (\(Self.mainThreadSQL)))").map(Self.summary)
        }
    }

    /// The newest main thread when `id` is nil, gone, or an older main thread, so a surface showing it can follow; nil when `id` already is the newest or is a side chat or an older kind of chat. One read, O(log S).
    public func newerMainThread(than id: String?) async -> String? {
        try? await database.reader.read { db -> String? in
            guard let newest = try String.fetchOne(db, sql: "SELECT id FROM (\(Self.mainThreadSQL))"), newest != id else { return nil }
            if let id, try Bool.fetchOne(db, sql: "SELECT side = 1 OR day IS NULL FROM segment WHERE id = ?", arguments: [id]) == true { return nil }
            return newest
        }
    }

    /// Whether an iPhone can have seen this conversation: it is the main thread, or a message in it came from the phone. O(log S + M) for its M messages, at worst.
    public func reachesPhone(_ id: String) async -> Bool {
        let found = try? await database.reader.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT id = (SELECT id FROM (\(Self.mainThreadSQL)))
                    OR EXISTS (SELECT 1 FROM message m JOIN message_via v ON v.message_id = m.id WHERE m.segment_id = segment.id AND v.channel = ?)
                FROM segment WHERE id = ?
                """, arguments: [TurnChannel.phone.rawValue, id])
        }
        return found == true
    }

    /// The main thread, made live again when the app restarted or it was closed. Nil when there is none.
    private func reopenMainThread() async throws -> String? {
        let found = try await database.writer.mappedWrite { db -> (id: String, session: String)? in
            guard let row = try Row.fetchOne(db, sql: Self.mainThreadSQL) else { return nil }
            try db.execute(sql: "UPDATE segment SET ended_at = NULL, close_reason = NULL WHERE id = ?", arguments: [row["id"] as String])
            return (try row.decode(forColumn: "id"), try row.decode(forColumn: "session_id"))
        }
        sessionID = found?.session
        return found?.id
    }

    /// A conversation of its own, such as one the command line keeps, in a session of its own. The live conversation is left alone,
    /// so a message goes to it by `append(to:)`.
    public func startConversation(source: String, now: Date = .now) async throws -> String {
        let session = Session(createdAt: now), segment = Segment(sessionId: session.id, startedAt: now, source: source)
        try await database.writer.mappedWrite { db in
            try session.insert(db)
            try segment.insert(db)
        }
        return segment.id
    }

    /// Replies a previous process left mid-stream keep their partial text and steps, marked interrupted.
    public func recoverOrphanedSegments(now: Date = .now) async throws {
        let touched = try await database.writer.mappedWrite { db -> Set<String> in
            var touched: Set<String> = []
            for var record in try MessageRecord.readable(MessageRecord.filter(sql: "status = 'streaming'"), in: db) {
                var reply = Reply(blocks: decodeContent(record.contentJson), end: nil)
                reply.finish(.interrupted)
                record.status = MessageRecord.Status.interrupted.rawValue
                record.contentJson = encodeContent(reply.blocks)
                try record.update(db)
                touched.insert(record.segmentId)
            }
            try db.execute(sql: "UPDATE segment SET ended_at = ?, close_reason = 'shutdown' WHERE ended_at IS NULL", arguments: [now])
            return touched
        }
        for id in touched { await changed(id) }
    }

    /// Reopens a past conversation as the live segment ("continue from History"): the current segment closes, the old one becomes active again,
    /// and future sends append to it. A missing chat leaves the existing live conversation untouched.
    public func resumeSegment(_ id: String, now: Date = .now) async throws {
        let previousID = segmentID
        try await database.writer.mappedWrite { db in
            guard var segment = try Segment.fetchOne(db, key: id) else {
                throw ChatError.invalidRequest("This conversation no longer exists.")
            }
            if let previousID, previousID != id, var previous = try Segment.fetchOne(db, key: previousID) {
                previous.endedAt = now
                previous.closeReason = Segment.CloseReason.idle.rawValue
                try previous.update(db)
            }
            segment.endedAt = nil
            segment.closeReason = nil
            try segment.update(db)
        }
        segmentID = id
    }

    /// `resumeSegment`, then the newest `limit` active messages, for a surface that shows the conversation.
    public func resumeConversation(_ id: String, limit: Int = 100, now: Date = .now) async throws -> [StoredMessage] {
        try await resumeSegment(id, now: now)
        return await recentMessages(inSegment: id, limit: limit)
    }

    /// Best-effort close of the live segment on app termination.
    public func closeCurrentSegment(now: Date = .now) async throws {
        if let segmentID {
            try await closeSegment(segmentID, reason: .shutdown, at: now)
            self.segmentID = nil
        }
    }

    /// User-facing rename in the History tab. An empty title restores the
    /// first-message preview.
    public func rename(segmentID: String, title: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await database.writer.mappedWrite { db in
            try db.execute(
                sql: "UPDATE segment SET title = ? WHERE id = ?",
                arguments: [trimmed.isEmpty ? nil : trimmed, segmentID]
            )
        }
        await changed(segmentID)
    }

    /// User-facing delete in the History tab: removes the conversation, its messages, their search rows, any attachment
    /// no other message uses, and the session once it has no conversations left.
    /// Deleting the live conversation starts a fresh one on next send.
    public func deleteSegment(_ id: String) async throws {
        let deletedSession = try await database.writer.mappedWrite { [attachments] db -> String? in
            let owner = try String.fetchOne(db, sql: "SELECT session_id FROM segment WHERE id = ?", arguments: [id])
            let files = try String.fetchAll(db, sql: "SELECT DISTINCT file FROM attachment_ref WHERE message_id IN (SELECT id FROM message WHERE segment_id = ?)", arguments: [id])
            try db.execute(sql: "DELETE FROM message WHERE segment_id = ?", arguments: [id])
            try Segment.deleteOne(db, key: id)
            var deleted: String?
            if let owner {
                try db.execute(sql: "DELETE FROM session WHERE id = ? AND NOT EXISTS (SELECT 1 FROM segment WHERE session_id = ?)", arguments: [owner, owner])
                if db.changesCount == 1 { deleted = owner }
            }
            let unused = try files.filter { try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM attachment_ref WHERE file = ?)", arguments: [$0])! }
            // After the commit and inside the writer queue, so a send of the same image cannot slip between check and delete.
            if let attachments, !unused.isEmpty { db.afterNextTransaction { _ in attachments.remove(unused) } }
            return deleted
        }
        if deletedSession == sessionID { sessionID = nil }
        if segmentID == id { segmentID = nil }
        await changed(id)
    }

    private static let purgedMarker = "past_day_chats_purged"
    private static let openTaskStatuses = "'queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused'"

    /// Runs once: removes the main chats from before the single main thread, with their messages, search rows, memory and channel rows, attachment files and folds.
    /// Side chats branched from a removed chat are first re-parented to the main thread. Kept: the main thread, every side chat, and any chat an open task reports to. Tasks are never deleted; a task of a removed chat loses only its `conversation` link.
    /// The readable copies in `~/.rick/history` are removed by the launch `HistoryMirror.reconcile()`, which drops files of chats that no longer exist.
    /// One transaction, O(T + M) for the T chats and M messages removed. Returns how many chats were removed.
    @discardableResult
    public func purgePastDayChats() async throws -> Int {
        try await database.writer.mappedWrite { [attachments] db -> Int in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM maintenance WHERE name = ?)", arguments: [Self.purgedMarker]) == true { return 0 }
            guard let main = try String.fetchOne(db, sql: "SELECT id FROM (\(Self.mainThreadSQL))") else {
                RickLog.notice("Past day chats were kept: there is no main thread yet")
                return 0
            }
            let targets = try Row.fetchAll(db, sql: """
                SELECT id, side FROM segment WHERE side = 0 AND day IS NOT NULL AND id <> ?
                AND NOT EXISTS (SELECT 1 FROM tasks WHERE tasks.conversation = segment.id AND tasks.status IN (\(Self.openTaskStatuses)))
                """, arguments: [main])
            // Safety guard: the main thread and side chats must never be removed, whatever the selection above says.
            if targets.contains(where: { ($0["side"] as Bool) || ($0["id"] as String) == main }) {
                RickLog.error("Past day chats were kept: the selection included the main thread or a side chat")
                return 0
            }
            let ids = targets.map { $0["id"] as String }
            var files: Set<String> = []
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                let (marks, arguments) = (databaseQuestionMarks(count: chunk.count), StatementArguments(chunk))
                // A side chat keeps working under the main thread once the chat it branched from is gone.
                try db.execute(sql: "UPDATE segment SET parent_id = ? WHERE parent_id IN (\(marks))", arguments: StatementArguments([main]) + arguments)
                files.formUnion(try String.fetchAll(db, sql: "SELECT DISTINCT file FROM attachment_ref WHERE message_id IN (SELECT id FROM message WHERE segment_id IN (\(marks)))", arguments: arguments))
                try db.execute(sql: "DELETE FROM message WHERE segment_id IN (\(marks))", arguments: arguments)
                try db.execute(sql: "UPDATE tasks SET conversation = NULL WHERE conversation IN (\(marks))", arguments: arguments)
                try db.execute(sql: "DELETE FROM segment WHERE id IN (\(marks))", arguments: arguments)
            }
            try db.execute(sql: "DELETE FROM session WHERE NOT EXISTS (SELECT 1 FROM segment WHERE segment.session_id = session.id)")
            let unused = try files.filter { try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM attachment_ref WHERE file = ?)", arguments: [$0])! }
            if let attachments, !unused.isEmpty { db.afterNextTransaction { _ in attachments.remove(Array(unused)) } }
            try db.execute(sql: "INSERT OR IGNORE INTO maintenance (name) VALUES (?)", arguments: [Self.purgedMarker])
            RickLog.notice("Removed \(ids.count) past day chats, kept the main thread and the side chats; \(unused.count) attachment files released")
            return ids.count
        }
    }

    private func openSegment(source: String, day: String, now: Date) async throws -> String {
        let sid: String
        if let sessionID {
            sid = sessionID
        } else {
            let session = Session(createdAt: now)
            try await database.writer.mappedWrite { db in try session.insert(db) }
            sessionID = session.id
            sid = session.id
        }
        let segment = Segment(sessionId: sid, startedAt: now, source: source, day: day)
        try await database.writer.mappedWrite { db in try segment.insert(db) }
        return segment.id
    }

    private func closeSegment(_ id: String, reason: Segment.CloseReason, at: Date) async throws {
        try await database.writer.mappedWrite { db in
            if var segment = try Segment.fetchOne(db, key: id) {
                segment.endedAt = at
                segment.closeReason = reason.rawValue
                try segment.update(db)
            }
        }
    }

    /// Adds a message to `segment`, or to the live conversation when nil. A given `id` that already exists writes nothing and is returned, so a note keyed by its source is added once.
    @discardableResult
    public func append(role: MessageRole, content: [ContentBlock], status: MessageRecord.Status,
                model: String? = nil, provider: String? = nil,
                kind: MessageRecord.Kind = .chat, to segment: String? = nil, id: String? = nil, replyTo: String? = nil, now: Date = .now) async throws -> String {
        guard let segmentID = segment ?? segmentID else { throw ChatError.invalidRequest("no active segment") }
        let messageID = id ?? UUID().uuidString
        // Attachment files are written, and the content encoded, before the write so the writer lock covers only SQL. A file written for a message that turns out to be a duplicate is content addressed and swept by `removeOrphans`.
        let stored = try content.map { try attachments?.stored($0) ?? $0 }
        let json = encodeContent(stored), preview = role == .user ? previewText(json) : ""
        let inserted = try await database.writer.mappedWrite { db -> Bool in
            if id != nil, try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE id = ?)", arguments: [messageID]) == true { return false }
            let maxSeq = try Int.fetchOne(db, sql:
                "SELECT COALESCE(MAX(seq), -1) FROM message WHERE segment_id = ?", arguments: [segmentID]) ?? -1
            let record = MessageRecord(
                id: messageID, segmentId: segmentID, seq: maxSeq + 1,
                role: MessageRecord.Role(rawValue: role.rawValue) ?? .assistant,
                status: status, contentJson: json,
                model: model, provider: provider, createdAt: now,
                kind: kind, replyToId: replyTo
            )
            try record.insert(db)
            for file in Self.files(in: stored) { try db.execute(sql: "INSERT OR IGNORE INTO attachment_ref (message_id, file) VALUES (?, ?)", arguments: [messageID, file]) }
            try db.execute(
                sql: "UPDATE segment SET message_count = message_count + 1, last_activity_at = ?, preview = CASE WHEN preview = '' AND ? = 'user' THEN ? ELSE preview END WHERE id = ?",
                arguments: [now, role.rawValue, preview, segmentID])
            return true
        }
        if inserted { await changed(segmentID) }
        return messageID
    }

    /// The files a message's images and the pictures of its replay name.
    private static func files(in content: [ContentBlock]) -> [String] {
        content.flatMap { block -> [String] in
            switch block {
            case .image(let image): [image.file].compactMap { $0 }
            case .replay(let replay): replay.pictures.compactMap(\.file)
            default: []
            }
        }
    }

    /// `model` and `provider` correct what a reply records once it is known what answered it.
    public func updateStatus(messageID: String, status: MessageRecord.Status, content: [ContentBlock]? = nil, model: String? = nil, provider: String? = nil, quickReplies: [String]? = nil) async throws {
        // Picture files and the encoding come before the write so the writer lock covers only SQL.
        let stored = try content?.map { block -> ContentBlock in
            guard case .replay = block else { return block }
            return try attachments?.stored(block) ?? block
        }
        let json = stored.map(encodeContentStatic)
        let owner = try await database.writer.mappedWrite { db -> String? in
            guard let owner = try String.fetchOne(db, sql: "SELECT segment_id FROM message WHERE id = ?", arguments: [messageID]) else { return nil }
            var changes = ["status = ?"], arguments: [(any DatabaseValueConvertible)?] = [status.rawValue]
            if let json { changes.append("content_json = ?"); arguments.append(json) }
            if let model { changes.append("model = ?"); arguments.append(model) }
            if let provider { changes.append("provider = ?"); arguments.append(provider) }
            if let quickReplies { changes.append("quick_replies = ?"); arguments.append(quickReplies.isEmpty ? nil : String(decoding: (try? JSONEncoder().encode(quickReplies)) ?? Data(), as: UTF8.self)) }
            try db.execute(sql: "UPDATE message SET \(changes.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(arguments + [messageID]))
            // A reply's own pictures count as references too, so deleting its conversation removes their files.
            for file in Self.files(in: stored ?? []) { try db.execute(sql: "INSERT OR IGNORE INTO attachment_ref (message_id, file) VALUES (?, ?)", arguments: [messageID, file]) }
            return owner
        }
        if let owner { await changed(owner, partial: status == .streaming) }
    }

    /// Keeps what Rick added to the newest user message of `segment` when it was sent, so the conversation replays that message as the model read it. An empty `context` clears it.
    public func setTurnContext(_ context: String, inSegment segment: String) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE message SET context = ? WHERE id = (SELECT id FROM message WHERE segment_id = ? AND role = 'user' AND kind = 'chat' AND active = 1 ORDER BY seq DESC LIMIT 1)", arguments: [context.isEmpty ? nil : context, segment])
        }
    }

    public func deactivateMessage(_ id: String) async throws {
        let owner = try await database.writer.mappedWrite { db -> String? in
            let owner = try String.fetchOne(db, sql: "SELECT segment_id FROM message WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE segment SET message_count = message_count - 1 WHERE id = (SELECT segment_id FROM message WHERE id = ? AND active = 1)", arguments: [id])
            try db.execute(sql: "UPDATE message SET active = 0 WHERE id = ?", arguments: [id])
            return owner
        }
        if let owner { await changed(owner) }
    }

    /// Records the facts that shaped each of these replies, replacing what was recorded before, so an empty list clears them. Rows of a deleted message cascade away.
    /// A stopped reply keeps its note, so this lands even when the calling task was cancelled.
    public func recordMemory(_ used: [MemoryUsed], for messageIDs: [String]) async throws {
        guard !messageIDs.isEmpty else { return }
        try await database.writer.shieldedWrite { db in
            for id in messageIDs {
                try db.execute(sql: "DELETE FROM message_memory WHERE message_id = ?", arguments: [id])
                for item in used {
                    try db.execute(sql: "INSERT OR REPLACE INTO message_memory (message_id, fact_id, text, recalled) VALUES (?, ?, ?, ?)", arguments: [id, item.factID, item.text, item.recalled])
                }
            }
        }
    }

    /// What a reply to `id` quotes, or nil when `id` is nil or the message is gone. A primary key read.
    public func quote(of id: String?) async -> ReplyQuote? {
        guard let id else { return nil }
        return try? await database.reader.read { db in
            try Self.quotes(for: [id], in: db)[id]
        }
    }

    /// Puts `emoji` on a message as `actor`'s reaction, replacing the one `actor` had; nil or empty clears it. Throws when `emoji` is not a single emoji or the message is gone.
    /// The clock only moves forward, so two quick changes on one device never tie. O(1) statements.
    public func setReaction(_ emoji: String?, by actor: ReactionActor, on messageID: String, now: Date = .now) async throws {
        let value: String
        if let emoji, !emoji.isEmpty {
            guard let single = Reaction.emoji(emoji) else { throw ChatError.invalidRequest("A reaction is one emoji.") }
            value = single
        } else {
            value = ""
        }
        let clock = Int((now.timeIntervalSince1970 * 1000).rounded())
        try await database.writer.shieldedWrite { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE id = ?)", arguments: [messageID]) == true else { throw ChatError.invalidRequest("That message no longer exists.") }
            if value.isEmpty {
                try db.execute(sql: "UPDATE message_reaction SET emoji = '', updated_at = MAX(?, updated_at + 1) WHERE message_id = ? AND actor = ? AND emoji <> ''", arguments: [clock, messageID, actor.rawValue])
            } else {
                try db.execute(sql: """
                    INSERT INTO message_reaction (message_id, actor, emoji, updated_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT (message_id, actor) DO UPDATE SET emoji = excluded.emoji, updated_at = MAX(excluded.updated_at, message_reaction.updated_at + 1)
                    """, arguments: [messageID, actor.rawValue, value, clock])
            }
        }
    }

    /// The reactions now on these messages, for a surface that must redraw after a model placed one. Messages without any are left out.
    public func reactions(ofMessages ids: [String]) async -> [String: MessageReactions] {
        (try? await database.reader.read { db in try Self.reactions(for: ids, in: db) }) ?? [:]
    }

    /// Rates one of Rick's replies, replacing the person's earlier rating; nil clears it. Throws when the message is gone or is not Rick's.
    /// The clock only moves forward, so two quick changes on one device never tie. O(1) statements.
    public func setRating(_ rating: MessageRating?, on messageID: String, now: Date = .now) async throws {
        let clock = Int((now.timeIntervalSince1970 * 1000).rounded())
        try await database.writer.shieldedWrite { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE id = ? AND role = 'assistant')", arguments: [messageID]) == true else { throw ChatError.invalidRequest("Only a reply from Rick can be rated.") }
            try db.execute(sql: """
                INSERT INTO message_rating (message_id, value, reason, updated_at) VALUES (?, ?, ?, ?)
                ON CONFLICT (message_id) DO UPDATE SET value = excluded.value, reason = excluded.reason, updated_at = MAX(excluded.updated_at, message_rating.updated_at + 1)
                """, arguments: [messageID, rating?.value.rawValue ?? 0, rating?.reason, clock])
        }
    }

    /// The ratings now on these messages, for a surface that must redraw after one changed. Unrated messages are left out.
    public func ratings(ofMessages ids: [String]) async -> [String: MessageRating] {
        (try? await database.reader.read { db in try Self.ratings(for: ids, in: db) }) ?? [:]
    }

    /// Marks a user message as sent from `channel`, which History shows beside it.
    public func record(via channel: String, for messageID: String) async throws {
        try await database.writer.shieldedWrite { db in
            try db.execute(sql: "INSERT OR REPLACE INTO message_via (message_id, channel) VALUES (?, ?)", arguments: [messageID, channel])
        }
    }

    /// Blanks this fact's text in the memory note of every reply that used it, since the person forgot it. The notes still say a memory was used. O(replies that used it).
    public func scrubMemory(factID: String) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE message_memory SET text = '' WHERE fact_id = ? AND text != ''", arguments: [factID])
        }
    }

    private struct SavedFold: Codable {
        var fold: FoldSnapshot?
        /// The newest message the summary covers: the conversation read back from the store starts after it.
        var boundary: Int
        /// The memory note the conversation's prompt carries, kept with the fold so it syncs with it.
        var memory: MemorySnapshot?
    }

    private static func savedFold(_ db: Database, _ segment: String) throws -> SavedFold? {
        try String.fetchOne(db, sql: "SELECT fold_json FROM segment WHERE id = ?", arguments: [segment]).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(SavedFold.self, from: $0) }
    }

    /// The fold a conversation was saved with, and the seq of the newest message it covers. Nil when it has none.
    public func fold(for segment: String) async -> (fold: FoldSnapshot, boundary: Int)? {
        (try? await database.reader.read { db in try Self.savedFold(db, segment) }).flatMap { saved in saved.fold.map { ($0, saved.boundary) } }
    }

    /// The memory note the conversation's prompt carries, taken again and kept only when `MemorySnapshot.isStale`, so its bytes, and the cached prompt, hold from turn to turn;
    /// with the changes since it was taken for the turn's context. Without a conversation, or when the store fails, the note is taken fresh. O(facts) and one read, a write when taken.
    public func memoryNote(for segment: String?, core: MemoryCore, now: Date = .now) async -> (snapshot: MemorySnapshot, delta: String?) {
        guard let segment else { return (MemorySnapshot.take(core, now: now), nil) }
        do {
            return try await database.writer.mappedWrite { db in
                var saved = try Self.savedFold(db, segment) ?? SavedFold(fold: nil, boundary: -1, memory: nil)
                let folds = saved.fold?.turns ?? 0
                if let kept = saved.memory, !kept.isStale(against: core, folds: folds) { return (kept, kept.delta(against: core)) }
                var taken = MemorySnapshot.take(core, now: now)
                taken.folds = folds
                saved.memory = taken
                try db.execute(sql: "UPDATE segment SET fold_json = ? WHERE id = ?", arguments: [String(decoding: try JSONEncoder().encode(saved), as: UTF8.self), segment])
                return (taken, nil)
            }
        } catch {
            RickLog.error("Could not keep the memory note with the conversation: \(error.localizedDescription)")
            return (MemorySnapshot.take(core, now: now), nil)
        }
    }

    /// Keeps `fold` with the conversation. Its boundary is the message before the first user turn it does not cover, found from the previous boundary by counting the user turns added since, O(log N + added).
    /// A fold older than the saved one, or one whose turns the conversation has no message for, is left out.
    public func setFold(_ fold: FoldSnapshot, for segment: String) async throws {
        try await database.writer.mappedWrite { db in
            let previous = try Self.savedFold(db, segment)
            let (covered, edge) = (previous?.fold?.turns ?? 0, previous?.boundary ?? -1)
            guard fold.turns >= covered else { return }
            var boundary = edge
            if fold.turns > covered {
                guard let next = try Int.fetchOne(db, sql: "SELECT seq FROM message WHERE segment_id = ? AND seq > ? AND role = 'user' AND kind = 'chat' AND active = 1 ORDER BY seq LIMIT 1 OFFSET ?", arguments: [segment, edge, fold.turns - covered]) else { return }
                boundary = next - 1
            }
            let json = String(decoding: try JSONEncoder().encode(SavedFold(fold: fold, boundary: boundary, memory: previous?.memory)), as: UTF8.self)
            try db.execute(sql: "UPDATE segment SET fold_json = ? WHERE id = ?", arguments: [json, segment])
        }
    }

    /// How the conversation stood when the turn now starting began, for the lines that tell the model what the person withdrew and how long they were away.
    public struct ThreadState: Sendable, Equatable {
        public enum Ending: Sendable, Equatable { case answered, stopped, failed(String) }
        /// How the newest reply before this turn ended.
        public let ending: Ending
        /// The person's words that reply answered, clipped.
        public let request: String
        /// Seconds since the person's last message before this turn's, or nil when there is none.
        public let idle: TimeInterval?
        /// One line per reply since the person's previous message that they rated or reacted to.
        public var feedback: [String] = []

        static let requestCharacters = 200
        /// An absence worth telling the model about.
        public static let awayAfter: TimeInterval = 30 * 60

        /// The lines a turn adds to its context, or "" when there is nothing to say. Values are fixed when the turn is prepared, so a replay of the message repeats them.
        public var note: String {
            var lines: [String] = []
            let cause: String? = switch ending {
            case .answered: nil
            case .stopped: "stopped by the user"
            case .failed(let message): "failed: " + String(message.prefix(Self.requestCharacters))
            }
            if let cause { lines.append("Previous request (\(cause)): \"\(request)\". Withdrawn.") }
            if let idle, idle >= Self.awayAfter {
                let hours = Int(idle / 3_600), days = hours / 24
                lines.append("Last exchange with the user was " + (days >= 2 ? "\(days) days" : hours >= 1 ? "\(hours) hour" + (hours == 1 ? "" : "s") : "\(Int(idle / 60)) minutes") + " ago.")
            }
            return (lines + feedback).joined(separator: "\n")
        }
    }

    private static func feedbackLine(for reply: StoredMessage, newest: Bool) -> String? {
        var marks: [String] = []
        if let rating = reply.rating {
            marks.append(rating.value == .up ? "marked it helpful" : "marked it not helpful" + (rating.reason.map { " (reason: \"\($0)\")" } ?? ""))
        }
        if let emoji = reply.reactions[.user] { marks.append("reacted \(emoji)") }
        guard !marks.isEmpty else { return nil }
        let subject = newest ? "your previous reply" : "your earlier reply \"\(String((reply.transcriptMessage?.plainText ?? "").prefix(40)))\""
        return "On \(subject), the user " + marks.joined(separator: " and ") + "."
    }

    /// The state of `segment` before the turn that is starting: the reply it ended with and the request that reply answered, from the newest few messages. O(log N).
    public func threadState(segment id: String, now: Date = .now) async -> ThreadState? {
        try? await database.reader.read { db -> ThreadState? in
            let records = try MessageRecord.readable(MessageRecord.filter(sql: "segment_id = ? AND \(Self.displayable) AND status != 'streaming'", arguments: [id]).order(Column("seq").desc).limit(12), in: db)
            // The message this turn answers is the newest one, and the reply row it started is not stored finished yet.
            var earlier = try Self.stored(records, in: db)[...]
            if earlier.first?.role == .user { earlier = earlier.dropFirst() }
            guard let reply = earlier.firstIndex(where: { $0.role == .assistant }) else { return nil }
            let asked = earlier[reply...].first { $0.role == .user }
            let ending: ThreadState.Ending = switch earlier[reply].reply.end {
            case .stopped, .interrupted: .stopped
            case .failed(let message), .unavailable(let message): .failed(message)
            default: .answered
            }
            let request = asked?.transcriptMessage?.plainText ?? ""
            // The replies after the person's previous message, newest first, come from the rows already read with their marks, so feedback costs no query. O(12).
            let feedback = earlier.prefix { $0.role == .assistant }.enumerated().compactMap { Self.feedbackLine(for: $1, newest: $0 == 0) }
            return ThreadState(ending: ending, request: String(request.prefix(ThreadState.requestCharacters)), idle: earlier.first { $0.role == .user }.map { now.timeIntervalSince($0.createdAt) }, feedback: feedback)
        }
    }

    /// Returns once the readable copies of all changes so far are on disk. Called before the app quits.
    public func flushHistory() async { await history?.flush() }

    /// Runs `run` with a conversation's id after each committed change to it, including its deletion; a reply still streaming does not count.
    public func whenChanged(_ run: @escaping @Sendable (String) -> Void) { observers.append(run) }

    /// Runs `run` with the conversations that iCloud or the direct link changed, once per applied batch. A change made here does not count.
    public func whenRemotelyChanged(_ run: @escaping @Sendable (Set<String>) -> Void) { remoteObservers.append(run) }

    private func changed(_ segmentID: String, partial: Bool = false) async {
        await history?.changed(segmentID, partial: partial)
        if !partial { for run in observers { run(segmentID) } }
    }

    /// Tells observers and the readable copy that iCloud changed these conversations. Their derived columns were already refreshed inside the apply transaction (`refreshDerived`).
    /// A live conversation another device deleted is let go, so the next send opens a fresh one.
    /// A live main thread that a newer one has replaced is let go too, so the next send joins the newest main thread and every device converges on it. A side chat the person opened stays.
    public func noteRemoteChange(_ segments: Set<String>) async {
        if let live = segmentID {
            if segments.contains(live), await startedAt(ofSegment: live) == nil { segmentID = nil }
            else if await newerMainThread(than: live) != nil { segmentID = nil }
        }
        for id in segments { await changed(id) }
        for run in remoteObservers { run(segments) }
    }

    /// Recomputes `message_count`, `last_activity_at` and `preview` of each segment from its messages, for a transaction that applied messages from iCloud.
    /// Per segment the count comes from the partial `message_active_seq` index without reading a row and the newest time from `message_segment_created`, O(log N + M) index entries for its M messages,
    /// plus a scan that stops at the first user message with text.
    public static func refreshDerived(_ segments: Set<String>, in db: Database) throws {
        for id in segments {
            guard let row = try Row.fetchOne(db, sql: "SELECT (SELECT COUNT(*) FROM message WHERE segment_id = ?1 AND active = 1) AS n, (SELECT MAX(created_at) FROM message WHERE segment_id = ?1) AS last", arguments: [id]) else { continue }
            var preview = ""
            let users = try String.fetchCursor(db, sql: "SELECT content_json FROM message WHERE segment_id = ? AND active = 1 AND role = 'user' ORDER BY seq", arguments: [id])
            while preview.isEmpty, let json = try users.next() { preview = previewText(json) }
            try db.execute(sql: "UPDATE segment SET message_count = ?, last_activity_at = COALESCE(?, started_at), preview = ? WHERE id = ?",
                           arguments: [row["n"] as Int, row["last"] as Date?, preview, id])
        }
    }

    /// The attachment files a stored message's content names, so a message that came from iCloud can rebuild its `attachment_ref` rows.
    public static func attachmentFiles(inContent json: String) -> [String] { files(in: decodeContent(json)) }

    // MARK: - History

    public struct SegmentSummary: Sendable, Identifiable, Equatable {
        public let id: String
        public let startedAt: Date
        public var title: String?
        public let preview: String
        public let messageCount: Int
        public let lastActivityAt: Date
        /// The surface that opened it: `notch`, `voice` or `cli`.
        public let source: String
        public var side = false
        public var pinnedFacts: [String] = []
        public var archived = false
        /// Kept at the top of the chat list.
        public var pinned = false
        /// The day a main chat belongs to, as `yyyy-MM-dd`. Nil for a side chat and for chats from before days were recorded.
        public var day: String?
        /// The day chat a side chat branched from, and that chat's day for a "from <date>" label. Nil when it has no parent or the parent has no day.
        public var parentID: String?
        public var parentDay: String?
    }

    /// Where the next page of segments starts: strictly older than this segment in (last activity, id) order.
    public struct SegmentCursor: Sendable, Hashable {
        public let lastActivityAt: Date
        public let id: String
    }

    public struct SegmentPage: Sendable {
        public let items: [SegmentSummary]
        public let next: SegmentCursor?
    }

    private static let summaryColumns = "id, started_at, title, preview, message_count, last_activity_at, source, side, pinned_facts, archived, pinned, day, parent_id, (SELECT p.day FROM segment p WHERE p.id = segment.parent_id) AS parent_day"

    /// An agent thread is named after the agent as it is now, and says so when the agent was deleted, so its history stays readable.
    private static func title(_ stored: String?, source: String) -> String? {
        guard source.hasPrefix(AgentProfiles.namespacePrefix) else { return stored }
        let id = String(source.dropFirst(AgentProfiles.namespacePrefix.count))
        if let live = AgentProfiles.current.first(where: { $0.id == id }) { return live.name }
        return String(localized: "\(stored ?? id) (deleted agent)", bundle: .module, comment: "Title of the chat thread of a deleted named agent; the argument is the agent's last name")
    }

    private static func summary(_ row: Row) throws -> SegmentSummary {
        SegmentSummary(id: try row.decode(forColumn: "id"), startedAt: try row.decode(forColumn: "started_at"), title: title(try row.decode(forColumn: "title"), source: try row.decode(forColumn: "source")),
                       preview: try row.decode(forColumn: "preview"), messageCount: try row.decode(forColumn: "message_count"), lastActivityAt: try row.decode(forColumn: "last_activity_at"), source: try row.decode(forColumn: "source"),
                       side: try row.decode(forColumn: "side"), pinnedFacts: (row["pinned_facts"] as String?).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? [], archived: try row.decode(forColumn: "archived"),
                       pinned: try row.decode(forColumn: "pinned"), day: try row.decode(forColumn: "day"), parentID: try row.decode(forColumn: "parent_id"), parentDay: try row.decode(forColumn: "parent_day"))
    }

    private static func cursor(_ row: Row) -> SegmentCursor? {
        guard let at = try? row.decode(Date.self, forColumn: "last_activity_at"), let id = try? row.decode(String.self, forColumn: "id") else { return nil }
        return SegmentCursor(lastActivityAt: at, id: id)
    }

    /// A row that no longer decodes is skipped and logged, so one bad conversation cannot empty a list.
    private static func summaries(_ rows: [Row]) -> [SegmentSummary] {
        rows.compactMap { row in
            do { return try summary(row) } catch { RickLog.error("Skipped unreadable conversation \(row["id"] as String? ?? "?"): \(error.localizedDescription)"); return nil }
        }
    }

    // MARK: - Side chats

    public static let maxPinnedFacts = 8, maxFactCharacters = 160

    /// A side chat of its own, in a session of its own, branched from the day chat `parent` when there is one. `brief` becomes its first message, so a topic moved out of another chat starts with what mattered. The live conversation is left alone.
    public func createSideChat(title: String, facts: [String] = [], brief: String? = nil, parent: String? = nil, source: String = "notch", now: Date = .now) async throws -> String {
        let session = Session(createdAt: now), name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let segment = Segment(sessionId: session.id, startedAt: now, title: name.isEmpty ? nil : name, source: source, side: true, pinnedFacts: Self.clean(facts), parentId: parent)
        try await database.writer.mappedWrite { db in
            try session.insert(db)
            try segment.insert(db)
        }
        if let brief, !brief.isEmpty { try await append(role: .user, content: [.text(brief)], status: .complete, to: segment.id, now: now) }
        await changed(segment.id)
        return segment.id
    }

    /// The one side chat of a named agent, made on first use. Its source is the agent's memory namespace, so the thread follows the id through renames. O(log S) on `segment_side`.
    public func agentThread(id agent: String, now: Date = .now) async throws -> String {
        let source = AgentProfiles.namespace(of: agent)
        if let found = try await database.reader.read({ db in try String.fetchOne(db, sql: "SELECT id FROM segment WHERE side = 1 AND source = ? LIMIT 1", arguments: [source]) }) { return found }
        return try await createSideChat(title: AgentProfiles.current.first { $0.id == agent }?.name ?? agent, source: source, now: now)
    }

    /// The one side chat of a watch, made on first use: every run posts its instructions and result here, and a reply continues it. Its source carries the watch id, so it follows a rename, which this call applies to the title. O(log S) on `segment_side`.
    public func watchThread(id watch: String, name: String, now: Date = .now) async throws -> String {
        let source = Self.watchSource + watch
        let found = try await database.reader.read { db in try Row.fetchOne(db, sql: "SELECT id, title FROM segment WHERE side = 1 AND source = ? LIMIT 1", arguments: [source]).map { ($0["id"] as String, $0["title"] as String?) } }
        guard let (id, title) = found else { return try await createSideChat(title: name, source: source, now: now) }
        if title != name {
            try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE segment SET title = ? WHERE id = ?", arguments: [name, id]) }
            await changed(id)
        }
        return id
    }

    public static let watchSource = "watch:"

    private static func clean(_ facts: [String]) -> [String] {
        Array(facts.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxFactCharacters)) }.filter { !$0.isEmpty }.prefix(maxPinnedFacts))
    }

    /// What a turn in this conversation reads about it, or nil when it is not a side chat.
    public func sideNote(for id: String) async -> String? {
        guard let side = try? await database.reader.read({ db in try Row.fetchOne(db, sql: "SELECT \(Self.summaryColumns) FROM segment WHERE id = ? AND side = 1", arguments: [id]).map(Self.summary) }) else { return nil }
        let name = side.title.map { " titled \"\($0)\"" } ?? ""
        let from = side.parentID == nil ? "" : " It branched from " + (side.parentDay.flatMap(Self.dayLabel).map { "the \($0) chat" } ?? "another chat") + "; that chat's messages are not part of this one."
        return "This is a side chat\(name), a topic kept apart from the daily chat.\(from)" + (side.pinnedFacts.isEmpty ? "" : " Pinned facts:\n" + side.pinnedFacts.map { "- " + $0 }.joined(separator: "\n"))
    }

    public func setPinnedFacts(_ facts: [String], for id: String) async throws {
        let json = String(decoding: try JSONEncoder().encode(Self.clean(facts)), as: UTF8.self)
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE segment SET pinned_facts = ? WHERE id = ? AND side = 1", arguments: [json, id]) }
    }

    public func setArchived(_ archived: Bool, for id: String) async throws {
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE segment SET archived = ? WHERE id = ? AND side = 1", arguments: [archived, id]) }
    }

    public func setPinned(_ pinned: Bool, for id: String) async throws {
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE segment SET pinned = ? WHERE id = ? AND side = 1", arguments: [pinned, id]) }
    }

    /// Deletes the message `id` (unless `keeping`) and every message after it in its conversation, in one transaction. Their reactions, ratings, memory notes and search rows go with them,
    /// the sync delete of each is queued by the message delete trigger, and the files no message uses any more are removed once it commits. A saved fold that reaches into the deleted part is cleared, so the model never reads what was removed.
    /// O(log N + K) for the K messages removed. Returns how many. Replies and quotes that pointed at a removed message can only be among the removed ones, since a message answers an earlier one.
    @discardableResult
    public func truncate(inSegment segment: String, from id: String, keeping: Bool = false) async throws -> Int {
        let removed = try await database.writer.mappedWrite { [attachments] db -> Int in
            guard let seq = try Int.fetchOne(db, sql: "SELECT seq FROM message WHERE id = ? AND segment_id = ?", arguments: [id, segment]) else { throw ChatError.invalidRequest("That message no longer exists.") }
            let from = keeping ? seq + 1 : seq
            let files = try String.fetchAll(db, sql: "SELECT DISTINCT file FROM attachment_ref WHERE message_id IN (SELECT id FROM message WHERE segment_id = ? AND seq >= ?)", arguments: [segment, from])
            try db.execute(sql: "DELETE FROM message WHERE segment_id = ? AND seq >= ?", arguments: [segment, from])
            let count = db.changesCount
            guard count > 0 else { return 0 }
            try db.execute(sql: "UPDATE segment SET fold_json = NULL WHERE id = ? AND fold_json IS NOT NULL AND COALESCE(json_extract(fold_json, '$.boundary'), 0) >= ?", arguments: [segment, from])
            try Self.refreshDerived([segment], in: db)
            let unused = try files.filter { try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM attachment_ref WHERE file = ?)", arguments: [$0])! }
            if let attachments, !unused.isEmpty { db.afterNextTransaction { _ in attachments.remove(unused) } }
            return count
        }
        if removed > 0 { await changed(segment) }
        return removed
    }

    /// One stored message, as it reads in its conversation. A primary key read.
    public func message(_ id: String) async -> StoredMessage? {
        try? await database.reader.read { db in
            try MessageRecord.readable(MessageRecord.filter(Column("id") == id), in: db).first.map { try Self.stored([$0], in: db)[0] }
        }
    }

    /// Of these message ids, the ones no longer stored or no longer active, for a surface that must drop rows another device deleted or took back. O(K log N).
    public func missing(ofMessages ids: [String]) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let found = try? await database.reader.read { db -> Set<String> in
            var present: Set<String> = []
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                present.formUnion(try String.fetchAll(db, sql: "SELECT id FROM message WHERE active = 1 AND id IN (\(databaseQuestionMarks(count: chunk.count)))", arguments: StatementArguments(chunk)))
            }
            return present
        }
        return found.map { Set(ids).subtracting($0) } ?? []
    }

    /// Side chats, pinned ones first and then newest activity first, kept apart from the paged list so an old one still shows. O(S log S) for the S side chats, a short list.
    public func sideChats(limit: Int = 100) async throws -> [SegmentSummary] {
        try await database.reader.read { db in
            try Self.summaries(Row.fetchAll(db, sql: "SELECT \(Self.summaryColumns) FROM segment WHERE side = 1 ORDER BY pinned DESC, last_activity_at DESC, id DESC LIMIT ?", arguments: [limit]))
        }
    }

    /// Chats a person had, as opposed to the command line's and evals' (source `cli`, or starting with `eval`).
    private static let manual = "(source != 'cli' AND source NOT LIKE 'eval%')"

    /// Newest conversation first. Keyset pagination on the `segment_activity` index and only the summary columns:
    /// a page costs O(log S + L) for S segments and page size L, however many messages exist.
    /// Conversations the command line or an eval made are left out unless `includeAutomation`; they cost a skipped row each, not a lookup.
    /// `switcherOnly` keeps only the main thread and the side chats.
    public func segments(after cursor: SegmentCursor? = nil, limit: Int = 40, includeAutomation: Bool = false, switcherOnly: Bool = false) async throws -> SegmentPage {
        try await database.reader.read { db in
            var sql = "SELECT \(Self.summaryColumns) FROM segment"
            var arguments = StatementArguments()
            var filters = includeAutomation ? [] : [Self.manual]
            if switcherOnly { filters.append(Self.inSwitcher) }
            if let cursor {
                filters.append("(last_activity_at, id) < (?, ?)")
                arguments += [cursor.lastActivityAt, cursor.id]
            }
            if !filters.isEmpty { sql += " WHERE " + filters.joined(separator: " AND ") }
            sql += " ORDER BY last_activity_at DESC, id DESC LIMIT ?"
            arguments += [limit + 1]
            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            let page = rows.prefix(limit)
            // From the rows fetched, not the readable ones, so a page of damaged rows still leads to the next.
            let next = rows.count > limit ? page.reversed().lazy.compactMap(Self.cursor).first : nil
            return SegmentPage(items: Self.summaries(Array(page)), next: next)
        }
    }

    /// "Nov 17" for a `yyyy-MM-dd` day key, in the person's locale; nil when the key is not one.
    public static func dayLabel(_ day: String) -> String? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// Where a background result goes. `fromDay` is set when it left an older main chat, for a "from Nov 14" label on the note.
    public struct ResultHome: Sendable, Equatable {
        public let segmentID: String
        public let fromDay: String?
        public init(segmentID: String, fromDay: String?) { self.segmentID = segmentID; self.fromDay = fromDay }
    }

    /// A result stays in the side chat it came from; from any other chat, or from none, it goes to the main thread, which is made when there is none. Check and insert share one transaction, so two callers never make two. O(log S).
    public func resultHome(origin: String?, now: Date = .now) async throws -> ResultHome {
        let day = dayKey(now)
        return try await database.writer.mappedWrite { db in
            var found: (side: Bool, day: String?)?
            if let origin {
                found = try Row.fetchOne(db, sql: "SELECT side, day FROM segment WHERE id = ?", arguments: [origin]).map { (try $0.decode(forColumn: "side"), try $0.decode(forColumn: "day")) }
            }
            if let origin, let found, found.side { return ResultHome(segmentID: origin, fromDay: nil) }
            if let thread = try String.fetchOne(db, sql: Self.mainThreadSQL) { return ResultHome(segmentID: thread, fromDay: origin == thread ? nil : found?.day) }
            let session = Session(createdAt: now), segment = Segment(sessionId: session.id, startedAt: now, day: day)
            try session.insert(db)
            try segment.insert(db)
            return ResultHome(segmentID: segment.id, fromDay: found?.day)
        }
    }

    public struct SearchHit: Sendable, Identifiable {
        public let summary: SegmentSummary
        public let messageID: String
        public let messageSeq: Int
        /// Matched words sit between `SessionManager.highlightStart` and `highlightEnd`.
        public let snippet: String
        public var id: String { summary.id }
    }

    public struct SearchPage: Sendable {
        public let hits: [SearchHit]
        public let next: SegmentCursor?
    }

    public static let highlightStart = "\u{1}"
    public static let highlightEnd = "\u{2}"

    /// Conversations containing every word of `text` (the last may be a prefix), newest first, each with its first
    /// matching message. The FTS5 pattern is built from tokens only, so no query syntax can be injected. A page costs
    /// O(M + K log K) to materialize and order the K conversations holding the M matching messages, plus L lookups
    /// that each stop at the first match inside one conversation.
    /// `from` and `to` keep conversations whose span (start to last activity) overlaps them, `excluding` leaves one out, and `offset` skips that many before the page; skipped ones cost no lookups.
    /// `foldedIn` limits one conversation to its messages up to `through`, such as the part of the live thread a fold has already shortened.
    public func search(_ text: String, after cursor: SegmentCursor? = nil, limit: Int = 40, from: Date? = nil, to: Date? = nil, excluding: String? = nil, offset: Int = 0, foldedIn: (segment: String, through: Int)? = nil) async throws -> SearchPage {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: String(text.prefix(256))) else { return SearchPage(hits: [], next: nil) }
        return try await database.reader.read { db in
            var sql = """
                SELECT \(Self.summaryColumns) FROM segment WHERE id IN (
                    SELECT m.segment_id FROM message_fts
                    JOIN message_key k ON k.id = message_fts.rowid JOIN message m ON m.id = k.message_id
                    WHERE message_fts MATCH ?) AND \(Self.manual) AND \(Self.inSwitcher)
                """
            var arguments: StatementArguments = [pattern]
            if let cursor {
                sql += " AND (last_activity_at, id) < (?, ?)"
                arguments += [cursor.lastActivityAt, cursor.id]
            }
            if let from {
                sql += " AND last_activity_at >= ?"
                arguments += [from]
            }
            if let to {
                sql += " AND started_at <= ?"
                arguments += [to]
            }
            if let excluding {
                sql += " AND id <> ?"
                arguments += [excluding]
            }
            if let foldedIn {
                sql += """
                     AND (id <> ? OR EXISTS (SELECT 1 FROM message_fts JOIN message_key k ON k.id = message_fts.rowid JOIN message m ON m.id = k.message_id
                    WHERE message_fts MATCH ? AND m.segment_id = segment.id AND m.seq <= ?))
                    """
                arguments += [foldedIn.segment, pattern, foldedIn.through]
            }
            sql += " ORDER BY last_activity_at DESC, id DESC LIMIT ? OFFSET ?"
            arguments += [limit + 1, max(offset, 0)]
            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            let items = Self.summaries(Array(rows.prefix(limit)))
            let hits = try items.compactMap { item -> SearchHit? in
                guard let best = try Row.fetchOne(db, sql: """
                    SELECT m.id, m.seq, snippet(message_fts, 0, ?, ?, '…', 16) AS snippet FROM message m
                    CROSS JOIN message_key k ON k.message_id = m.id CROSS JOIN message_fts ON message_fts.rowid = k.id
                    WHERE m.segment_id = ? AND message_fts MATCH ? AND m.seq <= ? ORDER BY m.seq LIMIT 1
                    """, arguments: [Self.highlightStart, Self.highlightEnd, item.id, pattern, item.id == foldedIn?.segment ? foldedIn?.through ?? Int.max : Int.max]) else { return nil }
                return SearchHit(summary: item, messageID: try best.decode(forColumn: "id"), messageSeq: try best.decode(forColumn: "seq"), snippet: try best.decode(forColumn: "snippet"))
            }
            return SearchPage(hits: hits, next: rows.count > limit ? items.last.map { SegmentCursor(lastActivityAt: $0.lastActivityAt, id: $0.id) } : nil)
        }
    }

    /// The conversation with this id, or nil when there is none.
    public func segment(_ id: String) async -> SegmentSummary? {
        try? await database.reader.read { db in try Row.fetchOne(db, sql: "SELECT \(Self.summaryColumns) FROM segment WHERE id = ?", arguments: [id]).map(Self.summary) }
    }

    /// The conversation's summary and its chat messages with `seq` within `radius` of `seq`, oldest first, or nil when there is no such conversation. O(log N + radius) for N messages in it.
    public func excerpt(inSegment id: String, around seq: Int, radius: Int) async throws -> (summary: SegmentSummary, messages: [StoredMessage])? {
        try await database.reader.read { db in
            guard let summary = try Row.fetchOne(db, sql: "SELECT \(Self.summaryColumns) FROM segment WHERE id = ?", arguments: [id]).map(Self.summary) else { return nil }
            let records = try MessageRecord.readable(MessageRecord.filter(sql: "segment_id = ? AND seq BETWEEN ? AND ? AND \(Self.displayable)", arguments: [id, seq - radius, seq + radius]).order(Column("seq")), in: db)
            return (summary, try Self.stored(records, in: db))
        }
    }

    public func startedAt(ofSegment id: String) async -> Date? {
        try? await database.reader.read { try Date.fetchOne($0, sql: "SELECT started_at FROM segment WHERE id = ?", arguments: [id]) }
    }

    /// One saved fact a reply drew on, with its text as it read then.
    public struct MemoryUsed: Sendable, Equatable {
        public let factID: String
        public let text: String
        public let recalled: Bool
        public init(factID: String, text: String, recalled: Bool) { self.factID = factID; self.text = text; self.recalled = recalled }
    }

    public struct StoredMessage: Sendable, Identifiable {
        public let id: String
        public let seq: Int
        public let role: MessageRole
        public let content: [ContentBlock]
        public let status: MessageRecord.Status
        public let createdAt: Date
        public let kind: String
        public let provider: String?
        /// What Rick added to a user message when it was sent, which the model reads with it each time the conversation is replayed.
        public let context: String?
        /// The facts this reply drew on, in the order they were recorded.
        public var memory: [MemoryUsed] = []
        /// The channel a user message arrived on when it was not the notch, such as `phone`.
        public var via: String?
        /// The message this one replied to, when that message still exists.
        public var replyTo: ReplyQuote?
        public var reactions: MessageReactions = [:]
        public var rating: MessageRating?
        /// The replies Rick suggested at the end of this answer, in the order it wrote them.
        public var quickReplies: [String] = []

        public var reply: Reply {
            let failure = content.compactMap { if case .failure(let message) = $0 { message } else { nil } }.first
            if status == .error, failure == nil {
                // Failed replies saved before failures became a block hold the message as their text.
                let message = Reply(blocks: content, end: nil).text
                return Reply(blocks: [], end: .failed(message.isEmpty ? "The previous reply failed. Try again or start a new conversation." : message), provider: provider)
            }
            return Reply(blocks: content, end: ReplyEnd(status: status, failure: failure), provider: provider)
        }

        public var transcriptMessage: NeutralMessage? {
            var message = RStore.transcriptMessage(role: role, content: content, status: status)
            message?.context = context
            if role == .user, let replyTo { message?.content.insert(replyTo.block, at: 0) }
            return message
        }
    }

    /// The active messages above `seq`, oldest first. O(log N + K) for the K returned.
    public func messages(inSegment id: String, after seq: Int = -1) async -> [StoredMessage] {
        (try? await database.reader.read { db -> [StoredMessage] in
            let records = try MessageRecord.readable(MessageRecord
                .filter(Column("segment_id") == id)
                .filter(Column("seq") > seq)
                .filter(Column("active") == true)
                .order(Column("seq")), in: db)
            return try Self.stored(records, in: db)
        }) ?? []
    }

    /// The newest `limit` active messages below `seq`, oldest first, so a transcript pages back from its oldest row. O(log N + limit).
    /// For a screen: a reply's replay payload, which only the model reads, is skipped without being built. A model transcript comes from `messages(inSegment:after:)`.
    public func recentMessages(inSegment id: String, before seq: Int = .max, limit: Int) async -> [StoredMessage] {
        (try? await database.reader.read { db -> [StoredMessage] in
            let records = try MessageRecord.readable(MessageRecord
                .filter(Column("segment_id") == id)
                .filter(Column("seq") < seq)
                .filter(Column("active") == true)
                .order(Column("seq").desc)
                .limit(limit), in: db)
            return try Self.stored(Array(records.reversed()), in: db, display: true)
        }) ?? []
    }

    /// What the model reads for these messages. Images are loaded from their files here, so a conversation costs
    /// memory for its pictures only while it is the one being continued.
    public func modelTranscript(from stored: [StoredMessage]) -> [NeutralMessage] {
        stored.compactMap(\.transcriptMessage).compactMap { message in
            // A reply whose picture file is gone loses its replay, so it replays from its text instead of without the picture.
            func loaded(_ source: ImageSource) -> ImageSource? {
                guard source.file != nil else { return source }
                guard let data = attachments?.data(for: source) else { return nil }
                var source = source
                source.base64Data = data.base64EncodedString()
                return source
            }
            let content = message.content.compactMap { block -> ContentBlock? in
                switch block {
                case .image(let source): loaded(source).map(ContentBlock.image)
                case .replay(let replay): replay.mappingPictures(loaded).map(ContentBlock.replay)
                default: block
                }
            }
            guard !content.isEmpty else { return nil }
            var loaded = NeutralMessage(role: message.role, content: content)
            loaded.context = message.context
            return loaded
        }
    }

    /// What a transcript row shows: the chat turns, not summaries or system notes.
    private static let displayable = "active = 1 AND kind = 'chat' AND role IN ('user', 'assistant')"

    /// Chunked below SQLite's variable limit. O(messages + facts the replies used).
    private static func stored(_ records: [MessageRecord], in db: Database, display: Bool = false) throws -> [StoredMessage] {
        let replies = records.filter { $0.role == MessageRecord.Role.assistant.rawValue }.map(\.id)
        var used: [String: [MemoryUsed]] = [:]
        var via: [String: String] = [:]
        let users = records.filter { $0.role == MessageRecord.Role.user.rawValue }.map(\.id)
        for start in stride(from: 0, to: users.count, by: 500) {
            let ids = users[start..<min(start + 500, users.count)]
            for row in try Row.fetchAll(db, sql: "SELECT message_id, channel FROM message_via WHERE message_id IN (\(databaseQuestionMarks(count: ids.count)))", arguments: StatementArguments(ids)) {
                via[row["message_id"]] = row["channel"]
            }
        }
        for start in stride(from: 0, to: replies.count, by: 500) {
            let ids = replies[start..<min(start + 500, replies.count)]
            let rows = try Row.fetchAll(db, sql: "SELECT message_id, fact_id, text, recalled FROM message_memory WHERE message_id IN (\(databaseQuestionMarks(count: ids.count))) ORDER BY rowid", arguments: StatementArguments(ids))
            for row in rows {
                do { used[try row.decode(forColumn: "message_id"), default: []].append(MemoryUsed(factID: try row.decode(forColumn: "fact_id"), text: try row.decode(forColumn: "text"), recalled: try row.decode(forColumn: "recalled"))) }
                catch { RickLog.error("Skipped unreadable memory use: \(error.localizedDescription)") }
            }
        }
        let quoted = try quotes(for: records.compactMap(\.replyToId), in: db)
        let marks = try reactions(for: records.map(\.id), in: db)
        let rated = try ratings(for: records.map(\.id), in: db)
        return records.map {
            var message = stored($0, display: display)
            message.memory = used[$0.id] ?? []; message.via = via[$0.id]
            message.quickReplies = $0.quickReplies.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
            message.replyTo = $0.replyToId.flatMap { quoted[$0] }; message.reactions = marks[$0.id] ?? [:]; message.rating = rated[$0.id]
            return message
        }
    }

    /// Chunked below SQLite's variable limit. O(ids log N).
    private static func rows(_ sql: (String) -> String, for ids: [String], in db: Database) throws -> [Row] {
        try stride(from: 0, to: ids.count, by: 500).flatMap { start in
            let chunk = ids[start..<min(start + 500, ids.count)]
            return try Row.fetchAll(db, sql: sql(databaseQuestionMarks(count: chunk.count)), arguments: StatementArguments(chunk))
        }
    }

    private static func quotes(for ids: [String], in db: Database) throws -> [String: ReplyQuote] {
        var found: [String: ReplyQuote] = [:]
        for row in try rows({ "SELECT id, role, content_json FROM message WHERE id IN (\($0))" }, for: ids, in: db) {
            let id: String = row["id"]
            found[id] = ReplyQuote(id: id, role: MessageRole(rawValue: row["role"]) ?? .assistant, content: decodeContent(row["content_json"]))
        }
        return found
    }

    private static func ratings(for ids: [String], in db: Database) throws -> [String: MessageRating] {
        var found: [String: MessageRating] = [:]
        for row in try rows({ "SELECT message_id, value, reason FROM message_rating WHERE value <> 0 AND message_id IN (\($0))" }, for: ids, in: db) {
            if let value = MessageRating.Value(rawValue: row["value"]) { found[row["message_id"]] = MessageRating(value, reason: row["reason"]) }
        }
        return found
    }

    private static func reactions(for ids: [String], in db: Database) throws -> [String: MessageReactions] {
        var found: [String: MessageReactions] = [:]
        for row in try rows({ "SELECT message_id, actor, emoji FROM message_reaction WHERE emoji <> '' AND message_id IN (\($0))" }, for: ids, in: db) {
            if let actor = ReactionActor(rawValue: row["actor"]) { found[row["message_id"], default: [:]][actor] = row["emoji"] }
        }
        return found
    }

    private static func stored(_ r: MessageRecord, display: Bool) -> StoredMessage {
        StoredMessage(
            id: r.id,
            seq: r.seq,
            role: MessageRole(rawValue: r.role) ?? .assistant,
            content: display ? decodeDisplayContent(r.contentJson) : decodeContent(r.contentJson),
            status: MessageRecord.Status(rawValue: r.status) ?? .complete,
            createdAt: r.createdAt,
            kind: r.kind,
            provider: r.provider,
            context: r.context
        )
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
        case .limited: .limited
        case .failed, .unavailable: .error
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
        case .limited: self = .limited
        case .error: self = .failed(failure ?? "")
        }
    }
}

/// What the model sees of a stored message: a reply's text and tool steps, and the replay of what it was sent. A stopped or interrupted
/// reply counts because the user saw it, even when all it did was run tool steps; failed and empty replies do not.
public func transcriptMessage(role: MessageRole, content: [ContentBlock], status: MessageRecord.Status) -> NeutralMessage? {
    guard status != .error, status != .streaming else { return nil }
    guard role == .assistant else { return content.isEmpty ? nil : NeutralMessage(role: role, content: content) }
    // A card is for the person, except that an undone one tells the model the reply's earlier words no longer hold, which the replay of what it was sent cannot say.
    let undone = content.contains { if case .widget(let card) = $0 { card.undoneNote != nil } else { false } }
    let message = NeutralMessage(role: .assistant, content: content.compactMap { block in
        switch block {
        case .text: block
        case .tool(let step): step.isTaskReport ? nil : block
        case .widget(let card): card.undoneNote.map(ContentBlock.text)
        case .replay: undone ? nil : block
        default: nil
        }
    })
    guard !message.plainText.isEmpty || message.content.contains(where: { if case .tool = $0 { true } else { false } }) else { return nil }
    guard status == .aborted || status == .interrupted else { return message }
    // Kept so the model knows what ran, marked so it never answers the cut text as an open request.
    return NeutralMessage(role: .assistant, content: message.content + [.text(cutOffMark)])
}

/// Added after a stopped or interrupted reply when it is replayed to the model.
public let cutOffMark = "\n[This earlier reply was cut off before it finished. It is not an open request.]"

// Content (de)serialization: kept free-standing so both actor and helpers share it.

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

/// `decodeContent` without the replay blocks: they are the largest part of a reply and no screen draws them.
func decodeDisplayContent(_ json: String) -> [ContentBlock] {
    guard let data = json.data(using: .utf8), let blocks = try? JSONDecoder().decode([DisplayBlock].self, from: data) else { return [] }
    return blocks.compactMap(\.block)
}

private struct DisplayBlock: Decodable {
    let block: ContentBlock?

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: any Decoder) throws {
        // Blocks are stored as `{"replay": {...}}`, one key naming the case.
        if let keyed = try? decoder.container(keyedBy: Key.self), keyed.allKeys.count == 1, keyed.allKeys[0].stringValue == "replay" {
            block = nil
        } else {
            block = try ContentBlock(from: decoder)
        }
    }
}

func previewText(_ json: String) -> String {
    plainText(json).prefix(80).description
}

/// All prose in a stored message's content JSON, flattened. The one place
/// that decides which block kinds count as text: previews, extraction, and
/// bootstrap must all see the same words.
func plainText(_ json: String) -> String {
    decodeContent(json)
        .compactMap { switch $0 { case .text(let t): t; case .mention(let m): m.text; default: nil } }
        .joined()
}

extension SessionManager: ChatSearching {
    public func search(_ query: String, from: Date?, to: Date?, viewing: String?, limit: Int, offset: Int) async throws -> ChatSearchPage {
        var folded: (segment: String, through: Int)?
        if let viewing { folded = (viewing, await fold(for: viewing)?.boundary ?? -1) }
        let page = try await search(query, limit: limit, from: from, to: to, offset: offset, foldedIn: folded)
        return ChatSearchPage(hits: page.hits.map { ChatHit(id: "\($0.summary.id):\($0.messageSeq)", title: $0.summary.title ?? $0.summary.preview, started: $0.summary.startedAt, messages: $0.summary.messageCount, snippet: $0.snippet) },
                              more: page.next != nil)
    }

    public func excerpt(of id: String, radius: Int) async throws -> ChatExcerpt? {
        guard let cut = id.lastIndex(of: ":"), let seq = Int(id[id.index(after: cut)...]) else { return nil }
        let segment = String(id[..<cut])
        guard let found = try await excerpt(inSegment: segment, around: seq, radius: radius) else { return nil }
        return ChatExcerpt(title: found.summary.title ?? found.summary.preview, started: found.summary.startedAt,
                           lines: found.messages.map { ChatExcerpt.Line(fromUser: $0.role == .user, text: $0.reply.text, isMatch: $0.seq == seq) }.filter { !$0.text.isEmpty })
    }
}

extension MessageRecord {
    /// The rows of `request` that decode. A damaged one is logged and left out, so it cannot hide the rest of its conversation or stop it from opening.
    static func readable(_ request: QueryInterfaceRequest<MessageRecord>, in db: Database) throws -> [MessageRecord] {
        try Row.fetchAll(db, request).compactMap(readable)
    }

    static func readable(_ row: Row) -> MessageRecord? {
        do { return try MessageRecord(row: row) } catch { RickLog.error("Skipped unreadable message \(row["id"] as String? ?? "?"): \(error.localizedDescription)"); return nil }
    }
}
