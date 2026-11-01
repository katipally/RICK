import Foundation
import GRDB
import RChat
import RHome

public struct EventSubscription: Sendable {
    /// Events before the oldest retained one were pruned, so the client should reload the task snapshot before the tail.
    public let truncated: Bool
    public let events: AsyncStream<EventEnvelope>
}

/// Durable tasks and their event log. Every change to a task and the events it produced commit in one transaction, so a crash
/// leaves either both or neither. Writes never suspend, so live delivery order equals `seq` order and a subscriber sees
/// each event exactly once: storage replay first, then the tail, with no window between them.
public actor TaskStore: TaskStoring {
    private struct Subscriber { let task: TaskID; let continuation: AsyncStream<EventEnvelope>.Continuation }
    private let writer: any DatabaseWriter
    private let keeping: Int
    private var subscribers: [UUID: Subscriber] = [:]

    /// Events older than the newest `maxEventsPerTask` of a task are pruned as new ones arrive.
    public init(database: RickDatabase, maxEventsPerTask: Int = 1000) {
        writer = database.writer
        keeping = max(maxEventsPerTask, 1)
    }

    public func create(_ record: TaskRecord, events: [RickEvent]) throws -> TaskRecord {
        let (saved, sent) = try writer.write { db -> (TaskRecord, [EventEnvelope]) in
            var record = record
            record.lastSeq = 0
            let sent = try Self.commit(&record, events, db, keeping: keeping, inserting: true)
            return (record, sent)
        }
        publish(sent)
        return saved
    }

    public func update(_ id: TaskID, _ change: @Sendable (inout TaskRecord) throws -> [RickEvent]) throws -> TaskRecord? {
        let result = try writer.write { db -> (TaskRecord, [EventEnvelope])? in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id]) else { return nil }
            var record = try Self.record(row)
            let events = try change(&record)
            return (record, try Self.commit(&record, events, db, keeping: keeping, inserting: false))
        }
        guard let (saved, sent) = result.map({ ($0.0, $0.1) }) else { return nil }
        publish(sent)
        return saved
    }

    public func task(_ id: TaskID) throws -> TaskRecord? {
        try writer.read { db in try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id]).map(Self.record) }
    }

    /// O(log n + limit) on `tasks_updated`. Rows that no longer decode are skipped.
    public func recent(limit: Int) throws -> [TaskRecord] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM tasks ORDER BY updated_at DESC, id DESC LIMIT ?", arguments: [max(limit, 0)]).compactMap { row in
                do { return try Self.record(row) } catch { RickLog.error("Skipped unreadable task row: \(error.localizedDescription)"); return nil }
            }
        }
    }

    /// O(k log n) for k running tasks, via the partial index `tasks_running`. A running row that cannot be read is failed as interrupted.
    public func recoverInterrupted() throws {
        let sent = try writer.write { db -> [EventEnvelope] in
            var sent: [EventEnvelope] = []
            for row in try Row.fetchAll(db, sql: "SELECT * FROM tasks WHERE status = 'running'") {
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

    public func importRecords(_ records: [TaskRecord]) throws -> Int {
        let (count, sent) = try writer.write { db -> (Int, [EventEnvelope]) in
            var count = 0, sent: [EventEnvelope] = []
            for var record in records where try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM tasks WHERE id = ?)", arguments: [record.id])! {
                record.lastSeq = 0
                sent += try Self.commit(&record, [.taskCreated(goal: record.goal, origin: record.origin), .taskStatus(status: record.status, reason: "imported")], db, keeping: keeping, inserting: true)
                count += 1
            }
            return (count, sent)
        }
        publish(sent)
        return count
    }

    /// Events of `id` with `seq > since`, oldest first, at most `limit`. O(log n + limit) on the `(task_id, seq)` key.
    public func events(of id: TaskID, since: UInt64 = 0, limit: Int = 500) throws -> EventPage {
        try writer.read { db in
            let events = try Row.fetchAll(db, sql: "SELECT seq, turn_id, at, v, event_json FROM task_events WHERE task_id = ? AND seq > ? ORDER BY seq LIMIT ?",
                                          arguments: [id, Int64(clamping: since), max(limit, 0)]).compactMap { row -> EventEnvelope? in
                do {
                    return EventEnvelope(v: row["v"], seq: row["seq"], taskID: id, turnID: row["turn_id"], at: row["at"],
                                         event: try JSONDecoder().decode(RickEvent.self, from: Data((row["event_json"] as String).utf8)))
                } catch { RickLog.error("Skipped unreadable event \(id)#\(row["seq"] as Int64): \(error.localizedDescription)"); return nil }
            }
            let oldest = try Int64.fetchOne(db, sql: "SELECT MIN(seq) FROM task_events WHERE task_id = ?", arguments: [id])
            return EventPage(events: events, truncated: oldest.map { UInt64($0) > since + 1 } ?? false)
        }
    }

    /// Replays retained events after `since` (0 for all), then delivers new ones. A consumer that falls more than
    /// 1,024 events behind is disconnected and resubscribes with its last `seq`.
    public func subscribe(_ id: TaskID, since: UInt64 = 0) throws -> EventSubscription {
        let backlog = try events(of: id, since: since, limit: keeping)
        let (stream, continuation) = AsyncStream.makeStream(of: EventEnvelope.self, bufferingPolicy: .bufferingOldest(keeping + 1024))
        for event in backlog.events { continuation.yield(event) }
        let key = UUID()
        subscribers[key] = Subscriber(task: id, continuation: continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.remove(key) } }
        return EventSubscription(truncated: backlog.truncated, events: stream)
    }

    private func remove(_ key: UUID) { subscribers[key] = nil }

    private func publish(_ events: [EventEnvelope]) {
        guard !subscribers.isEmpty else { return }
        for event in events {
            for (key, subscriber) in subscribers where subscriber.task == event.taskID {
                if case .dropped = subscriber.continuation.yield(event) { subscriber.continuation.finish(); subscribers[key] = nil }
            }
        }
    }

    private static func commit(_ record: inout TaskRecord, _ events: [RickEvent], _ db: Database, keeping: Int, inserting: Bool) throws -> [EventEnvelope] {
        let turn = "a\(record.attempts)"
        let envelopes = events.map { event -> EventEnvelope in
            record.lastSeq += 1
            return EventEnvelope(seq: record.lastSeq, taskID: record.id, turnID: turn, event: event)
        }
        let verification = try record.verification.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let values: StatementArguments = [record.status.rawValue, record.outcome?.rawValue, record.progress, record.report, record.attempts, record.restarts,
                                          record.pendingTool, record.outwardAt, verification, Int64(record.lastSeq), record.updatedAt, record.id]
        if inserting {
            try db.execute(sql: """
                INSERT INTO tasks (status, outcome, progress, report, attempts, restarts, pending_tool, outward_at, verification_json, last_seq, updated_at, id, origin, goal, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: values + [record.origin, record.goal, record.createdAt])
        } else {
            try db.execute(sql: """
                UPDATE tasks SET status = ?, outcome = ?, progress = ?, report = ?, attempts = ?, restarts = ?, pending_tool = ?, outward_at = ?,
                    verification_json = ?, last_seq = ?, updated_at = ? WHERE id = ?
                """, arguments: values)
        }
        for envelope in envelopes {
            try db.execute(sql: "INSERT INTO task_events (task_id, seq, turn_id, at, v, event_json) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [envelope.taskID, Int64(envelope.seq), envelope.turnID, envelope.at, envelope.v,
                                       String(decoding: try JSONEncoder().encode(envelope.event), as: UTF8.self)])
        }
        if Int(record.lastSeq) > keeping, !envelopes.isEmpty {
            try db.execute(sql: "DELETE FROM task_events WHERE task_id = ? AND seq <= ?", arguments: [record.id, Int64(record.lastSeq) - Int64(keeping)])
        }
        return envelopes
    }

    private static func record(_ row: Row) throws -> TaskRecord {
        guard let status = TaskStatus(rawValue: row["status"]) else { throw DatabaseError(message: "Unknown task status \(row["status"] as String)") }
        let outcome = try (row["outcome"] as String?).map { value -> TaskOutcome in
            guard let outcome = TaskOutcome(rawValue: value) else { throw DatabaseError(message: "Unknown task outcome \(value)") }
            return outcome
        }
        return TaskRecord(id: row["id"], origin: row["origin"], goal: row["goal"], status: status, outcome: outcome, progress: row["progress"], report: row["report"],
                          attempts: row["attempts"], restarts: row["restarts"], pendingTool: row["pending_tool"], outwardAt: row["outward_at"],
                          verification: (row["verification_json"] as String?).flatMap { try? JSONDecoder().decode(AgentTaskVerification.self, from: Data($0.utf8)) },
                          lastSeq: UInt64(clamping: row["last_seq"] as Int64), createdAt: row["created_at"], updatedAt: row["updated_at"])
    }
}
