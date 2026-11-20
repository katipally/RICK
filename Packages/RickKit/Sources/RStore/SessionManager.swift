import Foundation
import GRDB
import RChat
import RHome

/// Stores conversations and splits a session after the configured idle gap.
public actor SessionManager {
    private let database: RickDatabase
    /// Where images are kept as files. Without a store they stay inline in the message.
    public nonisolated let attachments: AttachmentStore?
    /// Told after every committed change so the readable copy of the chat follows.
    private let history: HistoryMirror?
    /// Idle gap after which the next message starts a new conversation.
    /// Any send resets the clock; user-configurable in Settings.
    private var idleGap: TimeInterval
    /// One main conversation per calendar day instead of splitting on idleness.
    private var splitsByDay = false
    /// The hour a day starts, so a night owl's after-midnight messages stay in the same day.
    private var dayStartHour = 4

    private var sessionID: String?
    private var segmentID: String?
    private var lastActivity: Date = .distantPast
    /// The live conversation never splits on its own: a side chat.
    private var liveHeld = false
    /// The day a past day's chat was reopened on. It stays live until that day ends, then the next turn goes to the new day's chat.
    private var reopenedOn: String?
    /// The live conversation's day, for a main chat.
    private var liveDay: String?
    /// The next message opens a fresh conversation, since the person asked for a new chat. By day that is a side chat branched from today's day chat, or the day chat itself when today has none.
    private var startFresh = false
    private var observers: [@Sendable (String) -> Void] = []

    public init(database: RickDatabase, attachments: AttachmentStore? = nil, history: HistoryMirror? = nil, idleGap: TimeInterval = 30 * 60) {
        self.database = database
        self.attachments = attachments
        self.history = history
        self.idleGap = idleGap
    }

    /// Zero or less means one conversation per day; anything else is the idle gap, at least a minute.
    public func setIdleGap(_ seconds: TimeInterval) {
        splitsByDay = seconds <= 0
        idleGap = max(60, seconds)
    }

    public func setDayStart(hour: Int) { dayStartHour = min(max(hour, 0), 12) }

    /// Follows the system time zone without building a calendar on every call.
    private static let calendar = Calendar.autoupdatingCurrent

    private func dayKey(_ date: Date) -> String {
        let calendar = Self.calendar
        let shifted = calendar.date(byAdding: .hour, value: -dayStartHour, to: date) ?? date
        let parts = calendar.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func shouldSplit(at now: Date) -> Bool {
        if liveHeld { return false }
        if let reopenedOn { return reopenedOn != dayKey(now) }
        return splitsByDay ? liveDay != dayKey(now) : now.timeIntervalSince(lastActivity) > idleGap
    }

    public struct TurnContext: Sendable {
        public let segmentID: String
        /// True when this turn opened a fresh segment (the previous conversation
        /// closed), the caller should reset its in-memory transcript.
        public let startedNewSegment: Bool
    }

    /// Returns the segment a new user turn belongs to, splitting if we've been idle. A segment this opens records `source` as the surface that opened it.
    public func beginUserTurn(source: String = "notch", now: Date = .now) async throws -> TurnContext {
        if let segmentID, !shouldSplit(at: now) {
            lastActivity = now
            return TurnContext(segmentID: segmentID, startedNewSegment: false)
        }
        if let segmentID {
            try await closeSegment(segmentID, reason: .idle, at: lastActivity)
        }
        let today = dayKey(now)
        let fresh = startFresh
        startFresh = false
        liveHeld = false
        reopenedOn = nil
        liveDay = today
        lastActivity = now
        if splitsByDay, fresh, let parent = try await newestDayChat(today) {
            let side = try await createSideChat(title: "", parent: parent.id, source: source, now: now)
            (segmentID, sessionID, liveHeld) = (side, nil, true)
            return TurnContext(segmentID: side, startedNewSegment: true)
        }
        if splitsByDay, !fresh, let reopened = try await reopenDayChat(today) {
            segmentID = reopened
            return TurnContext(segmentID: reopened, startedNewSegment: false)
        }
        let newSegment = try await openSegment(source: source, day: today, now: now)
        segmentID = newSegment
        return TurnContext(segmentID: newSegment, startedNewSegment: true)
    }

    /// A day's chat is its newest main conversation; older ones the same day are duplicates that read folds under it. O(log S) on `segment_day`.
    private static let newestDayChatSQL = "SELECT id, session_id FROM segment WHERE day = ? AND side = 0 ORDER BY started_at DESC LIMIT 1"

    private func newestDayChat(_ day: String) async throws -> (id: String, session: String)? {
        try await database.reader.read { db in
            try Row.fetchOne(db, sql: Self.newestDayChatSQL, arguments: [day]).map { (try $0.decode(forColumn: "id"), try $0.decode(forColumn: "session_id")) }
        }
    }

    /// Today's newest main conversation, made live again when the app restarted or the day's chat was closed. Nil when there is none.
    private func reopenDayChat(_ day: String) async throws -> String? {
        let found = try await database.writer.mappedWrite { db -> (id: String, session: String)? in
            guard let row = try Row.fetchOne(db, sql: Self.newestDayChatSQL, arguments: [day]) else { return nil }
            try db.execute(sql: "UPDATE segment SET ended_at = NULL, close_reason = NULL WHERE id = ?", arguments: [row["id"] as String])
            return (try row.decode(forColumn: "id"), try row.decode(forColumn: "session_id"))
        }
        sessionID = found?.session
        return found?.id
    }

    /// A conversation of its own, such as one the command line keeps, in a session of its own. The live conversation and its idle clock are left alone,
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
            for var record in try MessageRecord.readable(MessageRecord.filter(Column("status") == MessageRecord.Status.streaming.rawValue), in: db) {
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

    /// Reopens a past conversation as the live segment ("continue from
    /// History"): the current segment closes, the old one becomes active again,
    /// and future sends append to it.
    public func resumeSegment(_ id: String, now: Date = .now) async throws {
        _ = try await resumeConversation(id, now: now)
    }

    /// Validate, close the current conversation, reopen the destination and read
    /// its active messages in one transaction. A missing chat or read failure
    /// leaves the existing live conversation untouched.
    public func resumeConversation(_ id: String, now: Date = .now) async throws -> [StoredMessage] {
        let previousID = segmentID
        let (today, byDay) = (dayKey(now), splitsByDay)
        let (stored, side, past, day) = try await database.writer.mappedWrite { db -> ([StoredMessage], Bool, Bool, String?) in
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
            let records = try MessageRecord.readable(MessageRecord.filter(Column("segment_id") == id)
                .filter(Column("active") == true)
                .order(Column("seq")), in: db)
            return (try Self.stored(records, in: db), segment.side, byDay && !segment.side && segment.day != today, segment.day)
        }
        segmentID = id
        liveHeld = side
        reopenedOn = past ? today : nil
        liveDay = day
        lastActivity = now
        return stored
    }

    /// Best-effort close of the live segment on app termination.
    /// `startsFresh` is false when the person asked for nothing new, so the next message goes back to today's day chat instead of branching a side chat.
    public func closeCurrentSegment(startsFresh: Bool = true, now: Date = .now) async throws {
        if let segmentID {
            try await closeSegment(segmentID, reason: .shutdown, at: now)
            self.segmentID = nil
        }
        if startsFresh { startFresh = true }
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
        if segmentID == id {
            segmentID = nil
            lastActivity = .distantPast
        }
        await changed(id)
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

    /// Adds a message to `segment`, or to the live conversation when nil.
    @discardableResult
    public func append(role: MessageRole, content: [ContentBlock], status: MessageRecord.Status,
                model: String? = nil, provider: String? = nil,
                kind: MessageRecord.Kind = .chat, to segment: String? = nil, now: Date = .now) async throws -> String {
        guard let segmentID = segment ?? segmentID else { throw ChatError.invalidRequest("no active segment") }
        let id = UUID().uuidString
        try await database.writer.mappedWrite { [attachments] db in
            let stored = try content.map { try attachments?.stored($0) ?? $0 }
            let json = encodeContent(stored)
            let maxSeq = try Int.fetchOne(db, sql:
                "SELECT COALESCE(MAX(seq), -1) FROM message WHERE segment_id = ?", arguments: [segmentID]) ?? -1
            let record = MessageRecord(
                id: id, segmentId: segmentID, seq: maxSeq + 1,
                role: MessageRecord.Role(rawValue: role.rawValue) ?? .assistant,
                status: status, contentJson: json,
                model: model, provider: provider, createdAt: now,
                kind: kind
            )
            try record.insert(db)
            for file in Self.files(in: stored) { try db.execute(sql: "INSERT OR IGNORE INTO attachment_ref (message_id, file) VALUES (?, ?)", arguments: [id, file]) }
            try db.execute(
                sql: "UPDATE segment SET message_count = message_count + 1, last_activity_at = ?, preview = CASE WHEN preview = '' AND ? = 'user' THEN ? ELSE preview END WHERE id = ?",
                arguments: [now, role.rawValue, previewText(json), segmentID])
        }
        if segmentID == self.segmentID { lastActivity = now }
        await changed(segmentID)
        return id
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
    public func updateStatus(messageID: String, status: MessageRecord.Status, content: [ContentBlock]? = nil, model: String? = nil, provider: String? = nil) async throws {
        let owner = try await database.writer.mappedWrite { [attachments] db -> String? in
            guard var record = try MessageRecord.fetchOne(db, key: messageID) else { return nil }
            record.status = status.rawValue
            let stored = try content?.map { block -> ContentBlock in
                guard case .replay = block else { return block }
                return try attachments?.stored(block) ?? block
            }
            if let stored { record.contentJson = encodeContentStatic(stored) }
            if let model { record.model = model }
            if let provider { record.provider = provider }
            try record.update(db)
            // A reply's own pictures count as references too, so deleting its conversation removes their files.
            for file in Self.files(in: stored ?? []) { try db.execute(sql: "INSERT OR IGNORE INTO attachment_ref (message_id, file) VALUES (?, ?)", arguments: [messageID, file]) }
            return record.segmentId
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

    /// The memory block the conversation's first turn read, which later turns keep in its prompt so the cached prefix holds. Nil for a conversation that has none stored.
    public func memoryBlock(for segment: String) async -> String? {
        try? await database.reader.read { db in try String.fetchOne(db, sql: "SELECT memory FROM segment WHERE id = ?", arguments: [segment]) }
    }

    public func setMemoryBlock(_ block: String, for segment: String) async throws {
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE segment SET memory = ? WHERE id = ?", arguments: [block, segment]) }
    }

    /// Blanks this fact's text in the memory note of every reply that used it, since the person forgot it. The notes still say a memory was used. O(replies that used it).
    /// A stored memory block cannot be edited per fact, so every one is dropped and a conversation reads its memory again.
    public func scrubMemory(factID: String) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE segment SET memory = NULL WHERE memory IS NOT NULL")
            try db.execute(sql: "UPDATE message_memory SET text = '' WHERE fact_id = ? AND text != ''", arguments: [factID])
        }
    }

    /// Returns once the readable copies of all changes so far are on disk. Called before the app quits.
    public func flushHistory() async { await history?.flush() }

    /// Runs `run` with a conversation's id after each committed change to it, including its deletion; a reply still streaming does not count.
    public func whenChanged(_ run: @escaping @Sendable (String) -> Void) { observers.append(run) }

    private func changed(_ segmentID: String, partial: Bool = false) async {
        await history?.changed(segmentID, partial: partial)
        if !partial { for run in observers { run(segmentID) } }
    }

    // MARK: - History

    public struct SegmentSummary: Sendable, Identifiable {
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

    private static let summaryColumns = "id, started_at, title, preview, message_count, last_activity_at, source, side, pinned_facts, archived, day, parent_id, (SELECT p.day FROM segment p WHERE p.id = segment.parent_id) AS parent_day"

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
                       day: try row.decode(forColumn: "day"), parentID: try row.decode(forColumn: "parent_id"), parentDay: try row.decode(forColumn: "parent_day"))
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

    /// Side chats, newest activity first, kept apart from the paged list so an old one still shows. O(log S + L) on the `segment_side` index.
    public func sideChats(limit: Int = 100) async throws -> [SegmentSummary] {
        try await database.reader.read { db in
            try Self.summaries(Row.fetchAll(db, sql: "SELECT \(Self.summaryColumns) FROM segment WHERE side = 1 ORDER BY last_activity_at DESC, id DESC LIMIT ?", arguments: [limit]))
        }
    }

    /// Chats a person had, as opposed to the command line's and evals' (source `cli`, or starting with `eval`).
    private static let manual = "(source != 'cli' AND source NOT LIKE 'eval%')"

    /// Newest conversation first. Keyset pagination on the `segment_activity` index and only the summary columns:
    /// a page costs O(log S + L) for S segments and page size L, however many messages exist.
    /// Conversations the command line or an eval made are left out unless `includeAutomation`; they cost a skipped row each, not a lookup.
    public func segments(after cursor: SegmentCursor? = nil, limit: Int = 40, includeAutomation: Bool = false) async throws -> SegmentPage {
        try await database.reader.read { db in
            var sql = "SELECT \(Self.summaryColumns) FROM segment"
            var arguments = StatementArguments()
            var filters = includeAutomation ? [] : [Self.manual]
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

    /// One day of main chats: the day chat (the day's newest) with the older same-day ones folded under it, so a duplicate never shows as a second chat.
    public struct DayChat: Sendable, Identifiable {
        public let day: String
        public let chat: SegmentSummary
        public let folded: [SegmentSummary]
        /// Messages across the chat and everything folded under it.
        public let messageCount: Int
        public var id: String { day }
    }

    public struct DayChatPage: Sendable {
        public let items: [DayChat]
        /// Pass as `before` for the next page of older days.
        public let next: String?
    }

    /// Day chats, newest day first, strictly before `day` when given. One query: `segment_day` yields the page's `limit` + 1 distinct days in order,
    /// then their rows. O(log S + K) for the K main chats on those days, whatever else is stored.
    public func dayChats(before day: String? = nil, limit: Int = 30, includeAutomation: Bool = false) async throws -> DayChatPage {
        try await database.reader.read { db in
            let filter = "day IS NOT NULL AND side = 0" + (includeAutomation ? "" : " AND " + Self.manual)
            let sql = """
                SELECT \(Self.summaryColumns) FROM segment WHERE \(filter) AND day IN
                (SELECT DISTINCT day FROM segment WHERE \(filter) AND (? IS NULL OR day < ?) ORDER BY day DESC LIMIT ?)
                ORDER BY day DESC, started_at DESC, id DESC
                """
            var groups: [(day: String, chats: [SegmentSummary])] = []
            for chat in Self.summaries(try Row.fetchAll(db, sql: sql, arguments: [day, day, limit + 1])) {
                guard let chatDay = chat.day else { continue }
                if groups.last?.day == chatDay { groups[groups.count - 1].chats.append(chat) } else { groups.append((chatDay, [chat])) }
            }
            let page = groups.prefix(limit).map { DayChat(day: $0.day, chat: $0.chats[0], folded: Array($0.chats.dropFirst()), messageCount: $0.chats.reduce(0) { $0 + $1.messageCount }) }
            return DayChatPage(items: page, next: groups.count > limit ? page.last?.day : nil)
        }
    }

    /// The day key for `now`, with the day-start hour applied.
    public func today(now: Date = .now) -> String { dayKey(now) }

    /// "Nov 17" for a `yyyy-MM-dd` day key, in the person's locale; nil when the key is not one.
    public static func dayLabel(_ day: String) -> String? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// Today's day chat, made when today has none. Check and insert share one transaction, so two callers never make two. O(log S).
    public func todayChat(now: Date = .now) async throws -> String {
        let today = dayKey(now)
        return try await database.writer.mappedWrite { db in
            if let found = try String.fetchOne(db, sql: "SELECT id FROM segment WHERE day = ? AND side = 0 ORDER BY started_at DESC LIMIT 1", arguments: [today]) { return found }
            let session = Session(createdAt: now), segment = Segment(sessionId: session.id, startedAt: now, day: today)
            try session.insert(db)
            try segment.insert(db)
            return segment.id
        }
    }

    /// Where a background result goes. `fromDay` is set when it left a past day's chat, for a "from Nov 14" label on the note.
    public struct ResultHome: Sendable, Equatable {
        public let segmentID: String
        public let fromDay: String?
        public init(segmentID: String, fromDay: String?) { self.segmentID = segmentID; self.fromDay = fromDay }
    }

    /// A result stays in the side chat or today's day chat it came from; from a past day's chat, or from none, it goes to today's day chat. O(log S).
    public func resultHome(origin: String?, now: Date = .now) async throws -> ResultHome {
        let today = dayKey(now)
        var found: (side: Bool, day: String?)?
        if let origin {
            found = try await database.reader.read { db in try Row.fetchOne(db, sql: "SELECT side, day FROM segment WHERE id = ?", arguments: [origin]).map { (try $0.decode(forColumn: "side"), try $0.decode(forColumn: "day")) } }
        }
        if let origin, let found, found.side || found.day == today { return ResultHome(segmentID: origin, fromDay: nil) }
        return ResultHome(segmentID: try await todayChat(now: now), fromDay: found?.day)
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
    public func search(_ text: String, after cursor: SegmentCursor? = nil, limit: Int = 40, from: Date? = nil, to: Date? = nil, excluding: String? = nil, offset: Int = 0) async throws -> SearchPage {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: String(text.prefix(256))) else { return SearchPage(hits: [], next: nil) }
        return try await database.reader.read { db in
            var sql = """
                SELECT \(Self.summaryColumns) FROM segment WHERE id IN (
                    SELECT m.segment_id FROM message_fts
                    JOIN message_key k ON k.id = message_fts.rowid JOIN message m ON m.id = k.message_id
                    WHERE message_fts MATCH ?) AND \(Self.manual)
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
            sql += " ORDER BY last_activity_at DESC, id DESC LIMIT ? OFFSET ?"
            arguments += [limit + 1, max(offset, 0)]
            let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            let items = Self.summaries(Array(rows.prefix(limit)))
            let hits = try items.compactMap { item -> SearchHit? in
                guard let best = try Row.fetchOne(db, sql: """
                    SELECT m.id, m.seq, snippet(message_fts, 0, ?, ?, '…', 16) AS snippet FROM message m
                    CROSS JOIN message_key k ON k.message_id = m.id CROSS JOIN message_fts ON message_fts.rowid = k.id
                    WHERE m.segment_id = ? AND message_fts MATCH ? ORDER BY m.seq LIMIT 1
                    """, arguments: [Self.highlightStart, Self.highlightEnd, item.id, pattern]) else { return nil }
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
            return (summary, records.map(Self.stored))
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
            return message
        }
    }

    public func messages(inSegment id: String) async -> [StoredMessage] {
        (try? await database.reader.read { db -> [StoredMessage] in
            let records = try MessageRecord.readable(MessageRecord
                .filter(Column("segment_id") == id)
                .filter(Column("active") == true)
                .order(Column("seq")), in: db)
            return try Self.stored(records, in: db)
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

    public struct HistoryRow: Sendable, Identifiable {
        public let message: StoredMessage
        public let segmentID: String
        public let segmentStartedAt: Date
        /// The segment's oldest message, which a date divider sits above.
        public let startsSegment: Bool
        public var id: String { message.id }
    }

    /// Where the next page of older messages starts: messages of this segment with a lower `seq`, then older segments.
    public struct HistoryCursor: Sendable, Hashable {
        public let segmentLastActivityAt: Date
        public let segmentID: String
        /// 0 once the segment is used up.
        public let beforeSeq: Int
    }

    public struct HistoryPage: Sendable {
        /// Oldest first, ready to prepend.
        public let rows: [HistoryRow]
        public let next: HistoryCursor?
    }

    /// What a transcript row shows: the chat turns, not summaries or system notes.
    private static let displayable = "active = 1 AND kind = 'chat' AND role IN ('user', 'assistant')"

    private typealias SegmentHeader = (id: String, startedAt: Date, lastActivityAt: Date)

    private static func header(_ db: Database, _ id: String) throws -> SegmentHeader? {
        try Row.fetchOne(db, sql: "SELECT id, started_at, last_activity_at FROM segment WHERE id = ?", arguments: [id])
            .map { (try $0.decode(forColumn: "id"), try $0.decode(forColumn: "started_at"), try $0.decode(forColumn: "last_activity_at")) }
    }

    /// Up to `want` messages below `seq`, oldest first, and whether the segment has nothing older.
    private static func older(_ db: Database, _ segment: SegmentHeader, below seq: Int, want: Int) throws -> (rows: [HistoryRow], isFirst: Bool) {
        let records = try MessageRecord.readable(MessageRecord.filter(sql: "segment_id = ? AND seq < ? AND \(displayable)", arguments: [segment.id, seq])
            .order(Column("seq").desc).limit(want + 1), in: db)
        let isFirst = records.count <= want
        let messages = try stored(Array(records.prefix(want).reversed()), in: db)
        let rows = messages.enumerated().map { index, message in
            HistoryRow(message: message, segmentID: segment.id, segmentStartedAt: segment.startedAt, startsSegment: isFirst && index == 0)
        }
        return (rows, isFirst)
    }

    private static func cursor(_ segment: SegmentHeader, rows: [HistoryRow], isFirst: Bool) -> HistoryCursor {
        HistoryCursor(segmentLastActivityAt: segment.lastActivityAt, segmentID: segment.id, beforeSeq: isFirst ? 0 : rows.first?.message.seq ?? 0)
    }

    /// Older messages across every segment except `current`, newest segment first, for the Home transcript.
    /// A page walks segments by the `segment_activity` index and each segment by its `(segment_id, seq)` key, so it costs
    /// O(L + K log S) for L messages and K segments touched, independent of how much history lies below.
    public func earlierMessages(excluding current: String?, before cursor: HistoryCursor? = nil, limit: Int = 30) async throws -> HistoryPage {
        try await database.reader.read { db in
            var pages: [[HistoryRow]] = []
            var count = 0
            var resume = cursor
            var after = cursor.map { ($0.segmentLastActivityAt, $0.segmentID) }
            var next: HistoryCursor?
            while count < limit {
                var target: (segment: SegmentHeader, bound: Int)?
                if let resumed = resume, resumed.beforeSeq > 0, let segment = try Self.header(db, resumed.segmentID) { target = (segment, resumed.beforeSeq) }
                resume = nil
                if target == nil {
                    var sql = "SELECT id, started_at, last_activity_at FROM segment WHERE id IS NOT ?"
                    var arguments: StatementArguments = [current]
                    if let after {
                        sql += " AND (last_activity_at, id) < (?, ?)"
                        arguments += [after.0, after.1]
                    }
                    guard let row = try Row.fetchOne(db, sql: sql + " ORDER BY last_activity_at DESC, id DESC LIMIT 1", arguments: arguments) else {
                        next = nil
                        break
                    }
                    do { target = ((try row.decode(forColumn: "id"), try row.decode(forColumn: "started_at"), try row.decode(forColumn: "last_activity_at")), Int.max) } catch {
                        RickLog.error("Skipped unreadable conversation \(row["id"] as String? ?? "?") in history: \(error.localizedDescription)")
                        guard let lastActivity = try? row.decode(forColumn: "last_activity_at") as Date, let id = try? row.decode(forColumn: "id") as String else { next = nil; break }
                        after = (lastActivity, id)
                        continue
                    }
                }
                guard let (segment, bound) = target else { break }
                after = (segment.lastActivityAt, segment.id)
                let page = try Self.older(db, segment, below: bound, want: limit - count)
                pages.append(page.rows)
                count += page.rows.count
                next = Self.cursor(segment, rows: page.rows, isFirst: page.isFirst)
            }
            return HistoryPage(rows: pages.reversed().flatMap { $0 }, next: next)
        }
    }

    /// One conversation's messages below `seq` (the newest page when nil), oldest first.
    public func page(inSegment id: String, before seq: Int? = nil, limit: Int = 30) async throws -> HistoryPage {
        try await database.reader.read { db in
            guard let segment = try Self.header(db, id) else { return HistoryPage(rows: [], next: nil) }
            let page = try Self.older(db, segment, below: seq ?? Int.max, want: limit)
            return HistoryPage(rows: page.rows, next: page.isFirst ? nil : Self.cursor(segment, rows: page.rows, isFirst: false))
        }
    }

    /// One conversation's messages above `seq`, oldest first, and whether more follow.
    public func page(inSegment id: String, after seq: Int, limit: Int = 30) async throws -> (rows: [HistoryRow], hasMore: Bool) {
        try await database.reader.read { db in
            guard let segment = try Self.header(db, id) else { return ([], false) }
            let records = try MessageRecord.readable(MessageRecord.filter(sql: "segment_id = ? AND seq > ? AND \(Self.displayable)", arguments: [id, seq])
                .order(Column("seq")).limit(limit + 1), in: db)
            let rows = try Self.stored(Array(records.prefix(limit)), in: db).map { HistoryRow(message: $0, segmentID: id, segmentStartedAt: segment.startedAt, startsSegment: false) }
            return (rows, records.count > limit)
        }
    }

    /// Chunked below SQLite's variable limit. O(replies + facts they used).
    private static func stored(_ records: [MessageRecord], in db: Database) throws -> [StoredMessage] {
        let replies = records.filter { $0.role == MessageRecord.Role.assistant.rawValue }.map(\.id)
        var used: [String: [MemoryUsed]] = [:]
        for start in stride(from: 0, to: replies.count, by: 500) {
            let ids = replies[start..<min(start + 500, replies.count)]
            let rows = try Row.fetchAll(db, sql: "SELECT message_id, fact_id, text, recalled FROM message_memory WHERE message_id IN (\(databaseQuestionMarks(count: ids.count))) ORDER BY rowid", arguments: StatementArguments(ids))
            for row in rows {
                do { used[try row.decode(forColumn: "message_id"), default: []].append(MemoryUsed(factID: try row.decode(forColumn: "fact_id"), text: try row.decode(forColumn: "text"), recalled: try row.decode(forColumn: "recalled"))) }
                catch { RickLog.error("Skipped unreadable memory use: \(error.localizedDescription)") }
            }
        }
        return records.map { var message = stored($0); message.memory = used[$0.id] ?? []; return message }
    }

    private static func stored(_ r: MessageRecord) -> StoredMessage {
        StoredMessage(
            id: r.id,
            seq: r.seq,
            role: MessageRole(rawValue: r.role) ?? .assistant,
            content: decodeContent(r.contentJson),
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
    public func search(_ query: String, from: Date?, to: Date?, excluding: String?, limit: Int, offset: Int) async throws -> ChatSearchPage {
        let page = try await search(query, limit: limit, from: from, to: to, excluding: excluding, offset: offset)
        return ChatSearchPage(hits: page.hits.map { ChatHit(id: "\($0.summary.id):\($0.messageSeq)", title: $0.summary.title ?? $0.summary.preview, started: $0.summary.startedAt, messages: $0.summary.messageCount, snippet: $0.snippet) },
                              more: page.next != nil)
    }

    public func excerpt(of id: String, excluding: String?, radius: Int) async throws -> ChatExcerpt? {
        guard let cut = id.lastIndex(of: ":"), let seq = Int(id[id.index(after: cut)...]) else { return nil }
        let segment = String(id[..<cut])
        guard segment != excluding, let found = try await excerpt(inSegment: segment, around: seq, radius: radius) else { return nil }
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
