import Foundation
import GRDB
import RChat

public enum WaitState: String, Codable, Sendable { case pending, met, timedOut, cancelled }

/// A condition a task is waiting on. Rick checks it in code, with no model call, and resumes the task when it holds or the deadline passes.
/// `spec` is the probe's own JSON; the store treats it as text.
public struct WaitRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var taskID: TaskID
    public var kind: String
    public var spec: String
    public var summary: String
    public var createdAt: Date
    public var deadlineAt: Date
    public var nextCheckAt: Date
    /// Seconds between checks. A probe that cannot reach its target raises it, up to `WaitStore.slowestCheck`.
    public var checkEvery: Int
    public var failures: Int
    public var state: WaitState
    public var result: String?
    public var endedAt: Date?
}

public actor WaitStore {
    public static let perTask = 10
    public static let total = 50
    public static let slowestCheck = 900
    public static let keptEndedLimit = 100
    private let writer: any DatabaseWriter

    public init(database: RickDatabase) { writer = database.writer }

    static func install(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE waits (
                id TEXT PRIMARY KEY,
                task_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                spec TEXT NOT NULL,
                summary TEXT NOT NULL,
                created_at DATETIME NOT NULL,
                deadline_at DATETIME NOT NULL,
                next_check_at DATETIME NOT NULL,
                check_every INTEGER NOT NULL,
                failures INTEGER NOT NULL,
                state TEXT NOT NULL,
                result TEXT,
                ended_at DATETIME
            )
            """)
        try db.execute(sql: "CREATE INDEX waits_due ON waits (next_check_at) WHERE state = 'pending'")
        try db.execute(sql: "CREATE INDEX waits_task ON waits (task_id) WHERE state = 'pending'")
    }

    public func add(task: TaskID, kind: String, spec: String, summary: String, deadline: Date, checkEvery: Int, now: Date = .now) async throws -> WaitRecord {
        let added = try await writer.shieldedWrite { db in
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM waits WHERE task_id = ? AND state = 'pending'", arguments: [task])! < Self.perTask else { throw RoutineError("A task can wait on \(Self.perTask) things at once.") }
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM waits WHERE state = 'pending'")! < Self.total else { throw RoutineError("Rick is already watching \(Self.total) things. Cancel one first.") }
            let id = "w_" + UUID().uuidString.prefix(8).lowercased()
            try db.execute(sql: "INSERT INTO waits (id, task_id, kind, spec, summary, created_at, deadline_at, next_check_at, check_every, failures, state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'pending')",
                           arguments: [id, task, kind, spec, summary, now, deadline, now.addingTimeInterval(TimeInterval(checkEvery)), checkEvery])
            try db.execute(sql: "DELETE FROM waits WHERE state <> 'pending' AND rowid NOT IN (SELECT rowid FROM waits WHERE state <> 'pending' ORDER BY ended_at DESC, rowid DESC LIMIT ?)", arguments: [Self.keptEndedLimit])
            return try Self.fetch(db, id: id)!
        }
        NotificationCenter.default.announceScheduleChange()
        return added
    }

    public func wait(_ id: String) async throws -> WaitRecord? { try await writer.shieldedRead { db in try Self.fetch(db, id: id) } }

    /// Pending first, then the newest ended ones. At most `limit` rows.
    public func list(limit: Int = 100) async throws -> [WaitRecord] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM waits ORDER BY state = 'pending' DESC, COALESCE(ended_at, created_at) DESC, rowid DESC LIMIT ?", arguments: [max(limit, 0)]).map(Self.record) }
    }

    public func pending(of task: TaskID) async throws -> [WaitRecord] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM waits WHERE task_id = ? AND state = 'pending' ORDER BY created_at, rowid", arguments: [task]).map(Self.record) }
    }

    /// Pending waits whose task has stopped to wait and whose check or deadline has come. A wait set by a task that is still running is not checked,
    /// so it cannot fire before the task parks. O(log n + limit) on `waits_due`.
    public func due(now: Date, limit: Int = 20) async throws -> [WaitRecord] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: """
                SELECT w.* FROM waits w JOIN tasks t ON t.id = w.task_id
                WHERE w.state = 'pending' AND t.status = 'waiting' AND (w.next_check_at <= ? OR w.deadline_at <= ?)
                ORDER BY w.next_check_at LIMIT ?
                """, arguments: [now, now, limit]).map(Self.record)
        }
    }

    /// When the earliest pending wait has a check or a deadline coming, whether or not its task has stopped to wait. O(pending), at most `total`.
    public func nextDue() async throws -> Date? {
        try await writer.shieldedRead { db in try Date.fetchOne(db, sql: "SELECT MIN(MIN(next_check_at, deadline_at)) FROM waits WHERE state = 'pending'") }
    }

    public func reschedule(_ id: String, every: Int, failures: Int, now: Date) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE waits SET next_check_at = ?, check_every = ?, failures = ? WHERE id = ? AND state = 'pending'", arguments: [now.addingTimeInterval(TimeInterval(every)), every, failures, id])
        }
    }

    /// Ends a pending wait. True only for the call that ended it, so a wait resumes its task once however many callers race.
    @discardableResult
    public func end(_ id: String, _ state: WaitState, result: String, now: Date = .now) async throws -> Bool {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE waits SET state = ?, result = ?, ended_at = ? WHERE id = ? AND state = 'pending'", arguments: [state.rawValue, String(result.prefix(2000)), now, id])
            return db.changesCount == 1
        }
    }

    /// Cancels every pending wait of a task. Returns how many.
    @discardableResult
    public func cancelAll(of task: TaskID, reason: String, now: Date = .now) async throws -> Int {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE waits SET state = 'cancelled', result = ?, ended_at = ? WHERE task_id = ? AND state = 'pending'", arguments: [reason, now, task])
            return db.changesCount
        }
    }

    /// Cancels pending waits whose task is gone or has finished, which nothing could resume. O(pending).
    public func reconcile(now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE waits SET state = 'cancelled', result = 'The task ended.', ended_at = ? WHERE state = 'pending' AND NOT EXISTS (SELECT 1 FROM tasks t WHERE t.id = waits.task_id AND t.status IN ('running', 'waiting', 'queued', 'needsApproval', 'needsInput', 'paused'))", arguments: [now])
        }
    }

    private static func fetch(_ db: Database, id: String) throws -> WaitRecord? {
        try Row.fetchOne(db, sql: "SELECT * FROM waits WHERE id = ?", arguments: [id]).map(record)
    }

    private static func record(_ row: Row) throws -> WaitRecord {
        WaitRecord(id: row["id"], taskID: row["task_id"], kind: row["kind"], spec: row["spec"], summary: row["summary"], createdAt: row["created_at"], deadlineAt: row["deadline_at"],
                   nextCheckAt: row["next_check_at"], checkEvery: row["check_every"], failures: row["failures"], state: WaitState(rawValue: row["state"]) ?? .cancelled,
                   result: row["result"], endedAt: row["ended_at"])
    }
}
