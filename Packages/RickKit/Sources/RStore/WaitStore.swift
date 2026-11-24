import Foundation
import GRDB
import RChat
import RHome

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
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM waits ORDER BY state = 'pending' DESC, COALESCE(ended_at, created_at) DESC, rowid DESC LIMIT ?", arguments: [max(limit, 0)]).compactMap(Self.readable) }
    }

    public func pending(of task: TaskID) async throws -> [WaitRecord] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM waits WHERE task_id = ? AND state = 'pending' ORDER BY created_at, rowid", arguments: [task]).compactMap(Self.readable) }
    }

    /// What keeps a task from ending with its turn: the summaries of its pending waits, then its follow-ups. O(log n) on `waits_task` and `routines_follow_up`.
    public func parked(on task: TaskID) async throws -> [String] {
        try await writer.shieldedRead { db in
            try String.fetchAll(db, sql: "SELECT summary FROM waits WHERE task_id = ? AND state = 'pending' ORDER BY created_at, rowid", arguments: [task])
                + String.fetchAll(db, sql: "SELECT ? || name FROM routines WHERE task_id = ? AND action = 'prompt' AND status IN ('open', 'snoozed') ORDER BY created_at, rowid", arguments: [RoutineStore.followUpLabel, task])
        }
    }

    /// When each of `tasks` next looks again: the earliest check or deadline of its pending waits, or the next run of its follow-ups. A task with neither is absent.
    /// One grouped query. O(k log n) on `waits_task` and `routines_follow_up` for k tasks.
    public func nextChecks(of tasks: [TaskID]) async throws -> [TaskID: Date] {
        guard !tasks.isEmpty else { return [:] }
        let marks = databaseQuestionMarks(count: tasks.count)
        return try await writer.shieldedRead { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT task_id, MIN(at) AS at FROM (
                    SELECT task_id, MIN(next_check_at, deadline_at) AS at FROM waits WHERE state = 'pending' AND task_id IN (\(marks))
                    UNION ALL
                    SELECT task_id, next_at AS at FROM routines WHERE action = 'prompt' AND status IN ('open', 'snoozed') AND next_at IS NOT NULL AND task_id IN (\(marks))
                ) GROUP BY task_id
                """, arguments: StatementArguments(tasks + tasks))
            return Dictionary(rows.compactMap { row in (row["at"] as Date?).map { (row["task_id"] as String, $0) } }, uniquingKeysWith: min)
        }
    }

    /// Pending waits whose task has stopped to wait and whose check or deadline has come. A wait set by a task that is still running is not checked,
    /// so it cannot fire before the task parks. O(log n + limit) on `waits_due`.
    public func due(now: Date, limit: Int = 20) async throws -> [WaitRecord] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: """
                SELECT w.* FROM waits w JOIN tasks t ON t.id = w.task_id
                WHERE w.state = 'pending' AND t.status = 'waiting' AND (w.next_check_at <= ? OR w.deadline_at <= ?)
                ORDER BY w.next_check_at LIMIT ?
                """, arguments: [now, now, limit]).compactMap(Self.readable)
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

    /// Cancels every pending wait of a task, and dismisses its follow-ups. Returns how many.
    @discardableResult
    public func cancelAll(of task: TaskID, reason: String, now: Date = .now) async throws -> Int {
        let ended = try await writer.shieldedWrite { db -> (waits: Int, followUps: Int) in
            try db.execute(sql: "UPDATE waits SET state = 'cancelled', result = ?, ended_at = ? WHERE task_id = ? AND state = 'pending'", arguments: [reason, now, task])
            let waits = db.changesCount
            try db.execute(sql: "UPDATE routines SET status = 'dismissed', next_at = NULL, completed_at = ?, updated_at = ? WHERE task_id = ? AND action = 'prompt' AND status IN ('open', 'snoozed')", arguments: [now, now, task])
            return (waits, db.changesCount)
        }
        if ended.followUps > 0 { NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil) }
        return ended.waits + ended.followUps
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

    /// A row that no longer decodes is skipped and logged, so one bad wait cannot abort a scheduler tick.
    private static func readable(_ row: Row) -> WaitRecord? {
        do { return try record(row) } catch { RickLog.error("Skipped unreadable wait \(row["id"] as String): \(error.localizedDescription)"); return nil }
    }

    private static func record(_ row: Row) throws -> WaitRecord {
        WaitRecord(id: try row.decode(forColumn: "id"), taskID: try row.decode(forColumn: "task_id"), kind: try row.decode(forColumn: "kind"), spec: try row.decode(forColumn: "spec"),
                   summary: try row.decode(forColumn: "summary"), createdAt: try row.decode(forColumn: "created_at"), deadlineAt: try row.decode(forColumn: "deadline_at"),
                   nextCheckAt: try row.decode(forColumn: "next_check_at"), checkEvery: try row.decode(forColumn: "check_every"), failures: try row.decode(forColumn: "failures"),
                   state: WaitState(rawValue: try row.decode(forColumn: "state")) ?? .cancelled, result: try row.decode(forColumn: "result"), endedAt: try row.decode(forColumn: "ended_at"))
    }
}
