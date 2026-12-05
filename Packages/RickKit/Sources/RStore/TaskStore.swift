import Foundation
import GRDB
import RChat
import RHome

public struct EventSubscription: Sendable {
    /// Events before the oldest retained one were pruned, so the client should reload the task snapshot before the tail.
    public let truncated: Bool
    public let events: AsyncStream<EventEnvelope>
}

/// How long finished tasks stay. Running, waiting and paused tasks are never pruned. Events go with their task, so the event log is
/// bounded by `keepFinished` times the per-task event cap.
public struct TaskRetention: Sendable {
    public var keepFinished = 500
    public var maxAge: TimeInterval = 90 * 24 * 3600
    /// Remembered IDs of pruned tasks. Only IDs that may still have an old JSON file need remembering, so the oldest are dropped.
    public var keepTombstones = 10_000
    public init() {}
}

/// Durable tasks and their event log. Every change to a task and the events it produced commit in one transaction, so a crash
/// leaves either both or neither. `seq` comes from one counter for the whole engine, so it orders events across tasks and is the
/// resume cursor for a stream of all of them. Writes that publish and subscriptions take turns, so live delivery order equals `seq` order and a subscriber sees
/// each event exactly once: storage replay first, then the tail, with no window between them.
public actor TaskStore: TaskStoring {
    private struct Subscriber { let task: TaskID?; let continuation: AsyncStream<EventEnvelope>.Continuation }
    private let writer: any DatabaseWriter
    private let keeping: Int
    private let retention: TaskRetention
    private var createdSincePrune = 0
    private var subscribers: [UUID: Subscriber] = [:]
    private var turnTaken = false
    private var turnQueue: [CheckedContinuation<Void, Never>] = []

    /// Events older than the newest `maxEventsPerTask` of a task are pruned as new ones arrive.
    public init(database: RickDatabase, maxEventsPerTask: Int = 1000, retention: TaskRetention = TaskRetention()) {
        writer = database.writer
        keeping = max(maxEventsPerTask, 1)
        self.retention = retention
    }

    /// The database calls suspend, so another call could commit or subscribe between a commit and its `publish`. A call that publishes or subscribes holds the turn across both.
    private func takeTurn() async {
        if turnTaken { await withCheckedContinuation { turnQueue.append($0) } } else { turnTaken = true }
    }

    private func endTurn() {
        if turnQueue.isEmpty { turnTaken = false } else { turnQueue.removeFirst().resume() }
    }

    public func create(_ record: TaskRecord, events: [RickEvent]) async throws -> TaskRecord {
        await takeTurn()
        defer { endTurn() }
        let (saved, sent) = try await writer.shieldedWrite { db -> (TaskRecord, [EventEnvelope]) in
            var record = record
            record.lastSeq = 0
            let sent = try Self.commit(&record, events, db, keeping: keeping, inserting: true)
            return (record, sent)
        }
        publish(sent)
        createdSincePrune += 1
        if createdSincePrune >= 64 {
            createdSincePrune = 0
            do { _ = try await enforceRetention() } catch { RickLog.error("Could not prune old tasks: \(error.localizedDescription)") }
        }
        return saved
    }

    /// Deletes finished tasks beyond the newest `keepFinished` or older than `maxAge`, with their events, and remembers their IDs so
    /// legacy files are not imported again. Returns how many tasks went. Both limits cut a prefix of the `tasks_updated` order, so this
    /// is O(log n + keepFinished + deleted) plus the unfinished rows met on the way. The audit table is not touched.
    @discardableResult
    public func enforceRetention(now: Date = .now) async throws -> Int {
        try await writer.shieldedWrite { db in
            let finished = "status IN ('completed', 'failed', 'cancelled')"
            var cuts: [(String, StatementArguments)] = [("updated_at < ?", [now.addingTimeInterval(-retention.maxAge)])]
            if let edge = try Row.fetchOne(db, sql: "SELECT updated_at, id FROM tasks WHERE \(finished) ORDER BY updated_at DESC, id DESC LIMIT 1 OFFSET ?", arguments: [retention.keepFinished]) {
                cuts.append(("(updated_at, id) <= (?, ?)", [edge["updated_at"] as DatabaseValue, edge["id"] as DatabaseValue]))
            }
            var removed = 0
            for (condition, arguments) in cuts {
                let doomed = "SELECT id FROM tasks WHERE \(finished) AND \(condition)"
                try db.execute(sql: "INSERT OR IGNORE INTO task_tombstones (id) \(doomed)", arguments: arguments)
                if let newest = try Int64.fetchOne(db, sql: "SELECT MAX(seq) FROM task_events WHERE task_id IN (\(doomed))", arguments: arguments) {
                    try db.execute(sql: "UPDATE event_clock SET pruned_through = MAX(pruned_through, ?)", arguments: [newest])
                }
                try db.execute(sql: "DELETE FROM tasks WHERE id IN (\(doomed))", arguments: arguments)
                removed += db.changesCount
            }
            try db.execute(sql: "DELETE FROM task_tombstones WHERE rowid <= (SELECT rowid FROM task_tombstones ORDER BY rowid DESC LIMIT 1 OFFSET ?)", arguments: [retention.keepTombstones])
            return removed
        }
    }

    /// Deletes a finished task, its sub-agent tasks and their events, and remembers the ids as retention does. The audit table is not touched.
    /// Throws when any of them is still going. O(log n + k) for k tasks removed.
    @discardableResult
    public func remove(_ id: TaskID) async throws -> Int {
        try await writer.shieldedWrite { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, status FROM tasks WHERE id = ? OR root_id = ?", arguments: [id, id])
            guard !rows.isEmpty else { throw TaskStoreError("No task \(id).") }
            if let live = rows.first(where: { !["completed", "failed", "cancelled"].contains($0["status"] as String) }) {
                throw TaskStoreError("Task \(live["id"] as String) is \(live["status"] as String). Stop it first, then remove it.")
            }
            let tree = "SELECT id FROM tasks WHERE id = ? OR root_id = ?"
            try db.execute(sql: "INSERT OR IGNORE INTO task_tombstones (id) \(tree)", arguments: [id, id])
            if let newest = try Int64.fetchOne(db, sql: "SELECT MAX(seq) FROM task_events WHERE task_id IN (\(tree))", arguments: [id, id]) {
                try db.execute(sql: "UPDATE event_clock SET pruned_through = MAX(pruned_through, ?)", arguments: [newest])
            }
            try db.execute(sql: "DELETE FROM tasks WHERE id IN (\(tree))", arguments: [id, id])
            return db.changesCount
        }
    }

    public func update(_ id: TaskID, _ change: @Sendable (inout TaskRecord) throws -> [RickEvent]) async throws -> TaskRecord? {
        await takeTurn()
        defer { endTurn() }
        let result = try await writer.shieldedWrite { db -> (TaskRecord, [EventEnvelope])? in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id]) else { return nil }
            var record = try Self.record(row)
            let events = try change(&record)
            return (record, try Self.commit(&record, events, db, keeping: keeping, inserting: false))
        }
        guard let (saved, sent) = result.map({ ($0.0, $0.1) }) else { return nil }
        publish(sent)
        return saved
    }

    public func task(_ id: TaskID) async throws -> TaskRecord? {
        try await writer.shieldedRead { db in try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id]).map(Self.record) }
    }

    /// O(log n + limit) on `tasks_updated`, plus the rows of `origin` met on the way. Rows that no longer decode are skipped.
    public func recent(limit: Int, excluding origin: String? = nil) async throws -> [TaskRecord] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: "SELECT * FROM tasks \(origin == nil ? "" : "WHERE origin <> ? ")ORDER BY updated_at DESC, id DESC LIMIT ?",
                             arguments: StatementArguments(origin.map { [$0] } ?? []) + [max(limit, 0)]).compactMap(Self.readable)
        }
    }

    /// The statuses of a task that is not over. `tasks_open` is built on exactly this text, so a query must repeat it to use the index.
    static let openStatuses = "status IN ('queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused')"
    /// A task Rick keeps on its in-flight list: a started task or crew, one given a done-when, or a parked chat turn. Mirrors `TaskRecord.inLedger`.
    private static let member = "parent_id IS NULL AND role IS NULL AND (origin IN ('\(TaskRecord.backgroundOrigin)', '\(TaskRecord.crewOrigin)') OR done_when IS NOT NULL OR status = 'waiting')"
    public static let maxOpenTracked = 50

    /// What the Tasks inbox lists: every task not from a chat, the chat turns on the ledger, and chat turns waiting on an approval. A chat question is answered in the chat, so it is not listed.
    private static let listed = "(origin <> '\(TaskRecord.chatOrigin)' OR status = 'needsApproval' OR (status <> 'needsInput' AND parent_id IS NULL AND role IS NULL AND (done_when IS NOT NULL OR status = 'waiting')))"

    /// Every listed task that is not over, then the `limit` newest that are, newest first, so frequent short runs never push older open work out of the list.
    /// O(log n + open count) on `tasks_open`, and O(log n + limit + chat rows met on the way) on `tasks_updated`, then a sort of the result.
    public func inbox(limit: Int) async throws -> [TaskRecord] {
        try await writer.shieldedRead { db in
            let open = try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE \(Self.openStatuses) AND \(Self.listed)")
            let ended = try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status IN ('completed', 'failed', 'cancelled') AND \(Self.listed) ORDER BY updated_at DESC, id DESC LIMIT ?", arguments: [max(limit, 0)])
            return (open + ended).compactMap(Self.readable).sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        }
    }

    /// The ledger in one read: up to `openLimit` open items, up to `endedLimit` that ended after `since`, newest first, and how many are open in all.
    /// O(log n + openLimit + open count) on `tasks_open`, and O(log n + endedLimit + rows from `since` that are not members) on `tasks_updated`.
    public func ledger(openLimit: Int, endedLimit: Int, endedSince since: Date) async throws -> (open: [TaskRecord], ended: [TaskRecord], openCount: Int) {
        try await writer.shieldedRead { db in
            let open = try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE \(Self.openStatuses) AND \(Self.member) ORDER BY updated_at DESC, id DESC LIMIT ?", arguments: [openLimit]).compactMap(Self.readable)
            let ended = try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status IN ('completed', 'failed', 'cancelled') AND updated_at >= ? AND \(Self.member) ORDER BY updated_at DESC, id DESC LIMIT ?", arguments: [since, endedLimit]).compactMap(Self.readable)
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE \(Self.openStatuses) AND \(Self.member)")!
            return (open, ended, count)
        }
    }

    /// The in-flight block a chat turn carries, "" when nothing is in flight or the store cannot be read. Three queries.
    public func inFlight(waits: WaitStore, contextTokens: Int, now: Date = .now) async -> String {
        guard let found = try? await ledger(openLimit: 40, endedLimit: 8, endedSince: now.addingTimeInterval(-3 * 24 * 3600)) else { return "" }
        let checks = (try? await waits.nextChecks(of: found.open.filter { $0.status == .waiting }.map(\.id))) ?? [:]
        return TaskLedger.render(open: found.open, ended: found.ended, openCount: found.openCount, checks: checks, now: now, contextTokens: contextTokens)
    }

    /// Tasks whose id starts with `prefix`, at most `limit`, by a range scan of the primary key. O(log n + limit).
    public func tasks(withPrefix prefix: String, limit: Int = 5) async throws -> [TaskRecord] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE id >= ? AND id < ? ORDER BY id LIMIT ?", arguments: [prefix, prefix + "\u{10FFFF}", max(limit, 0)]).compactMap(Self.readable)
        }
    }

    /// Puts task `id` on the ledger, or, when `key` names another open item, updates that item instead. Returns the item and whether it is that other one.
    /// Throws when the ledger already holds `maxOpenTracked` open items and this would add one. O(log n) on `tasks_key` and `tasks_open`.
    public func track(_ id: TaskID, title: String?, doneWhen: String, waitingOn: String?, key: String?, now: String?) async throws -> (task: TaskRecord, merged: Bool)? {
        await takeTurn()
        defer { endTurn() }
        let result = try await writer.shieldedWrite { db -> (TaskRecord, [EventEnvelope], Bool)? in
            let twin = try key.flatMap { try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE key = ? AND \(Self.openStatuses) AND \(Self.member) LIMIT 1", arguments: [$0]) }
            guard let row = try twin ?? Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id]) else { return nil }
            var record = try Self.record(row)
            if !record.inLedger, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE \(Self.openStatuses) AND \(Self.member)")! >= Self.maxOpenTracked {
                throw TaskStoreError("The in-flight list already holds \(Self.maxOpenTracked) open items. Finish or cancel one first.")
            }
            record.apply(title: title, doneWhen: doneWhen, waitingOn: waitingOn, now: now)
            record.key = key.map { String($0.prefix(TaskRecord.Ledger.key)) } ?? record.key
            record.updatedAt = .now
            return (record, try Self.commit(&record, [.notice(text: "Tracking: " + (record.title ?? record.doneWhen ?? ""))], db, keeping: keeping, inserting: false), twin != nil && record.id != id)
        }
        guard let (saved, sent, merged) = result.map({ ($0.0, $0.1, $0.2) }) else { return nil }
        publish(sent)
        return (saved, merged)
    }

    /// The helpers of crew `root`, oldest first. O(log n + k) on `tasks_root`.
    public func workers(of root: TaskID) async throws -> [TaskRecord] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE root_id = ? AND role IS NOT NULL ORDER BY created_at, id", arguments: [root]).compactMap(Self.readable) }
    }

    /// The helpers of every crew in `roots`, oldest first, in one query. O(log n + k) on `tasks_root`.
    public func workers(ofAny roots: [TaskID]) async throws -> [TaskRecord] {
        guard !roots.isEmpty else { return [] }
        return try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE root_id IN (\(databaseQuestionMarks(count: roots.count))) AND role IS NOT NULL ORDER BY created_at, id", arguments: StatementArguments(roots)).compactMap(Self.readable)
        }
    }

    /// Tasks waiting to run again after a restart, oldest first. Scans the retained tasks, which retention bounds.
    public func queued() async throws -> [TaskRecord] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status = 'queued' ORDER BY created_at, id").compactMap(Self.readable) }
    }

    /// Tasks paused on a wait or on the person's answer, oldest first. Scans the retained tasks, which retention bounds.
    public func parked() async throws -> [TaskRecord] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status IN ('waiting', 'needsInput') ORDER BY created_at, id").compactMap(Self.readable) }
    }

    /// O(k log n) for k running tasks, via the partial indexes `tasks_running` and `tasks_approving`. A running row that cannot be read is failed as interrupted.
    public func recoverInterrupted() async throws {
        await takeTurn()
        defer { endTurn() }
        let sent = try await writer.shieldedWrite { db -> [EventEnvelope] in
            var sent: [EventEnvelope] = []
            for row in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status = 'running' UNION ALL SELECT * FROM tasks WHERE status = 'needsApproval'") {
                guard var record = try? Self.record(row) else {
                    try db.execute(sql: "UPDATE tasks SET status = 'failed', outcome = 'interrupted', pending_tool = NULL WHERE id = ?", arguments: [row["id"] as String])
                    continue
                }
                sent += try Self.commit(&record, record.recoverAfterCrash(), db, keeping: keeping, inserting: false)
            }
            return sent
        }
        publish(sent)
    }

    /// Ends each task that has waited on the person's answer for longer than `age` as cancelled, with why, so a question nobody answered does not sit in Needs you for good.
    /// Returns how many ended. O(log n + k) on `tasks_open`, k the open tasks.
    @discardableResult
    public func expireStale(olderThan age: TimeInterval = 3 * 86_400, now: Date = .now) async throws -> Int {
        await takeTurn()
        defer { endTurn() }
        let note = "Expired: no answer in \(Int(age / 86_400)) days"
        let (ended, sent) = try await writer.shieldedWrite { db -> (Int, [EventEnvelope]) in
            var ended = 0, sent: [EventEnvelope] = []
            for row in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE \(Self.openStatuses) AND status = 'needsInput' AND updated_at < ?", arguments: [now.addingTimeInterval(-age)]) {
                guard var record = try? Self.record(row) else { continue }
                record.status = .cancelled; record.outcome = .cancelled; record.progress = note; record.updatedAt = now
                sent += try Self.commit(&record, [.turnEnded(status: .cancelled, outcome: .cancelled), .taskStatus(status: .cancelled, reason: note)], db, keeping: keeping, inserting: false)
                ended += 1
            }
            return (ended, sent)
        }
        publish(sent)
        return ended
    }

    /// Events of `id` with `seq > since`, oldest first, at most `limit`. O(log n + limit) on the `(task_id, seq)` key.
    public func events(of id: TaskID, since: UInt64 = 0, limit: Int = 500) async throws -> EventPage {
        try await writer.shieldedRead { db in try Self.page(db, task: id, since: since, limit: limit) }
    }

    /// The last `limit` events of `id`, oldest first. O(log n + limit).
    public func newestEvents(of id: TaskID, limit: Int = 200) async throws -> EventPage {
        try await writer.shieldedRead { db in try Self.page(db, task: id, since: 0, limit: limit, newest: true) }
    }

    /// Events of every task with `seq > since`, oldest first, at most `limit`. O(log n + limit) on `task_events_seq`.
    public func events(since: UInt64 = 0, limit: Int = 500) async throws -> EventPage {
        try await writer.shieldedRead { db in try Self.page(db, task: nil, since: since, limit: limit) }
    }

    /// Replays retained events after `since` (0 for all), then delivers new ones. A consumer that falls more than
    /// 1,024 events behind is disconnected and resubscribes with its last `seq`.
    public func subscribe(_ id: TaskID, since: UInt64 = 0) async throws -> EventSubscription { try await subscribe(task: id, since: since) }

    /// The same for every task, in one order. When more than the replay buffer is owed, only the newest part is replayed and
    /// `truncated` is set, so the client reloads snapshots and the tail stays contiguous.
    public func subscribe(since: UInt64 = 0) async throws -> EventSubscription { try await subscribe(task: nil, since: since) }

    private func subscribe(task: TaskID?, since: UInt64) async throws -> EventSubscription {
        await takeTurn()
        defer { endTurn() }
        let (backlog, truncated) = try await writer.shieldedRead { db -> ([EventEnvelope], Bool) in
            let owed = try Self.page(db, task: task, since: since, limit: keeping + 1, newest: true)
            return (Array(owed.events.suffix(keeping)), owed.truncated || owed.events.count > keeping)
        }
        let (stream, continuation) = AsyncStream.makeStream(of: EventEnvelope.self, bufferingPolicy: .bufferingOldest(keeping + 1024))
        for event in backlog { continuation.yield(event) }
        let key = UUID()
        subscribers[key] = Subscriber(task: task, continuation: continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.remove(key) } }
        return EventSubscription(truncated: truncated, events: stream)
    }

    private func remove(_ key: UUID) { subscribers[key] = nil }

    private func publish(_ events: [EventEnvelope]) {
        guard !subscribers.isEmpty else { return }
        for event in events {
            for (key, subscriber) in subscribers where subscriber.task == nil || subscriber.task == event.taskID {
                if case .dropped = subscriber.continuation.yield(event) { subscriber.continuation.finish(); subscribers[key] = nil }
            }
        }
    }

    /// `newest` takes the last `limit` events after `since` instead of the first, still returned oldest first.
    private static func page(_ db: Database, task: TaskID?, since: UInt64, limit: Int, newest: Bool = false) throws -> EventPage {
        let order = newest ? "DESC" : "ASC"
        let events = try Row.fetchAll(db, sql: "SELECT task_id, seq, turn_id, at, v, event_json FROM task_events WHERE \(task == nil ? "" : "task_id = ? AND ")seq > ? ORDER BY seq \(order) LIMIT ?",
                                      arguments: StatementArguments(task.map { [$0] } ?? []) + [Int64(clamping: since), max(limit, 0)]).compactMap { row -> EventEnvelope? in
            do {
                return EventEnvelope(v: try row.decode(forColumn: "v"), seq: try row.decode(forColumn: "seq"), taskID: try row.decode(forColumn: "task_id"), turnID: try row.decode(forColumn: "turn_id"), at: try row.decode(forColumn: "at"),
                                     event: try JSONDecoder().decode(RickEvent.self, from: Data((try row.decode(forColumn: "event_json") as String).utf8)))
            } catch { RickLog.error("Skipped unreadable event \(row["task_id"] as String? ?? "?")#\(row["seq"] as Int64? ?? 0): \(error.localizedDescription)"); return nil }
        }
        let pruned = try Int64.fetchOne(db, sql: task == nil ? "SELECT pruned_through FROM event_clock" : "SELECT pruned_through FROM tasks WHERE id = ?", arguments: task.map { [$0] } ?? []) ?? 0
        return EventPage(events: newest ? events.reversed() : events, truncated: Int64(clamping: since) < pruned)
    }

    private static func commit(_ record: inout TaskRecord, _ events: [RickEvent], _ db: Database, keeping: Int, inserting: Bool) throws -> [EventEnvelope] {
        let turn = "a\(record.attempts)"
        var clock = events.isEmpty ? 0 : try Int64.fetchOne(db, sql: "SELECT last_seq FROM event_clock")!
        let envelopes = events.map { event -> EventEnvelope in
            clock += 1
            record.lastSeq = UInt64(clock)
            return EventEnvelope(seq: record.lastSeq, taskID: record.id, turnID: turn, event: event)
        }
        let verification = try record.verification.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let values: StatementArguments = [record.status.rawValue, record.outcome?.rawValue, record.progress, record.report, record.attempts, record.restarts,
                                          record.pendingTool, record.outwardAt, verification, Int64(record.lastSeq), record.updatedAt, envelopes.count]
        let ledger: StatementArguments = [record.title, record.doneWhen, record.waitingOn, record.key]
        if inserting {
            try db.execute(sql: """
                INSERT INTO tasks (status, outcome, progress, report, attempts, restarts, pending_tool, outward_at, verification_json, last_seq, updated_at, event_count, id, origin, goal, created_at, parent_id, root_id, conversation, role, title, done_when, waiting_on, key)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: values + [record.id, record.origin, record.goal, record.createdAt, record.parentID, record.rootID, record.conversation, record.role] + ledger)
        } else {
            try db.execute(sql: """
                UPDATE tasks SET status = ?, outcome = ?, progress = ?, report = ?, attempts = ?, restarts = ?, pending_tool = ?, outward_at = ?,
                    verification_json = ?, last_seq = ?, updated_at = ?, event_count = event_count + ?, title = ?, done_when = ?, waiting_on = ?, key = ? WHERE id = ?
                """, arguments: values + ledger + [record.id])
        }
        guard !envelopes.isEmpty else { return [] }
        try db.execute(sql: "UPDATE event_clock SET last_seq = ?", arguments: [clock])
        for envelope in envelopes {
            try db.execute(sql: "INSERT INTO task_events (task_id, seq, turn_id, at, v, event_json) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [envelope.taskID, Int64(envelope.seq), envelope.turnID, envelope.at, envelope.v,
                                       String(decoding: try JSONEncoder().encode(envelope.event), as: UTF8.self)])
        }
        let excess = try Int.fetchOne(db, sql: "SELECT event_count - ? FROM tasks WHERE id = ?", arguments: [keeping, record.id])!
        if excess > 0, let cutoff = try Int64.fetchOne(db, sql: "SELECT seq FROM task_events WHERE task_id = ? ORDER BY seq LIMIT 1 OFFSET ?", arguments: [record.id, excess - 1]) {
            try db.execute(sql: "DELETE FROM task_events WHERE task_id = ? AND seq <= ?", arguments: [record.id, cutoff])
            try db.execute(sql: "UPDATE tasks SET event_count = ?, pruned_through = ? WHERE id = ?", arguments: [keeping, cutoff, record.id])
            try db.execute(sql: "UPDATE event_clock SET pruned_through = MAX(pruned_through, ?)", arguments: [cutoff])
        }
        return envelopes
    }

    /// A row that no longer decodes is skipped and logged, so one bad task cannot hide the rest.
    private static func readable(_ row: Row) -> TaskRecord? {
        do { return try record(row) } catch { RickLog.error("Skipped unreadable task \(row["id"] as String? ?? "?"): \(error.localizedDescription)"); return nil }
    }

    private static func record(_ row: Row) throws -> TaskRecord {
        let rawStatus: String = try row.decode(forColumn: "status")
        guard let status = TaskStatus(rawValue: rawStatus) else { throw DatabaseError(message: "Unknown task status \(rawStatus)") }
        let outcome = try (row["outcome"] as String?).map { value -> TaskOutcome in
            guard let outcome = TaskOutcome(rawValue: value) else { throw DatabaseError(message: "Unknown task outcome \(value)") }
            return outcome
        }
        return TaskRecord(id: try row.decode(forColumn: "id"), origin: try row.decode(forColumn: "origin"), goal: try row.decode(forColumn: "goal"), status: status, outcome: outcome,
                          progress: try row.decode(forColumn: "progress"), report: try row.decode(forColumn: "report"), attempts: try row.decode(forColumn: "attempts"), restarts: try row.decode(forColumn: "restarts"),
                          pendingTool: try row.decode(forColumn: "pending_tool"), outwardAt: try row.decode(forColumn: "outward_at"),
                          verification: (row["verification_json"] as String?).flatMap { try? JSONDecoder().decode(AgentTaskVerification.self, from: Data($0.utf8)) },
                          lastSeq: UInt64(clamping: try row.decode(forColumn: "last_seq") as Int64), createdAt: try row.decode(forColumn: "created_at"), updatedAt: try row.decode(forColumn: "updated_at"),
                          parentID: try row.decode(forColumn: "parent_id"), rootID: try row.decode(forColumn: "root_id"), conversation: try row.decode(forColumn: "conversation"), role: try row.decode(forColumn: "role"),
                          title: try row.decode(forColumn: "title"), doneWhen: try row.decode(forColumn: "done_when"), waitingOn: try row.decode(forColumn: "waiting_on"), key: try row.decode(forColumn: "key"))
    }
}

public struct TaskStoreError: Error, LocalizedError {
    public let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
