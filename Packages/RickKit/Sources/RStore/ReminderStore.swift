import Foundation
import GRDB
import RChat
import RHome

public enum ReminderStatus: String, Codable, Sendable { case open, done, snoozed, dismissed }

/// One of Rick's own reminders, kept apart from Apple Reminders. It is due at `dueAt`; `notifiedAt` says it was surfaced, so nothing shows it twice.
public struct Reminder: Codable, Sendable, Equatable, Identifiable {
    /// A reminder surfaced later than this after its time counts as missed.
    public static let grace: TimeInterval = 600
    public var id: String
    public var title: String
    public var dueAt: Date
    /// `.every` or `.daily`. Completing a recurring reminder moves `dueAt` to the next time instead of ending it.
    public var recurrence: RoutineSchedule?
    /// Why Rick set it, in a sentence the person can read back.
    public var why: String
    public var frameID: Int64?
    public var chatID: String?
    public var meetingID: String?
    public var taskID: TaskID?
    public var status: ReminderStatus
    public var notifiedAt: Date?
    public var createdAt: Date
    public var completedAt: Date?

    public var isLive: Bool { status == .open || status == .snoozed }
}

public struct ReminderDraft: Sendable, Equatable {
    public var title: String
    public var dueAt: Date
    public var recurrence: RoutineSchedule?
    public var why: String
    public var frameID: Int64?
    public var chatID: String?
    public var meetingID: String?
    public var taskID: TaskID?

    public init(title: String, dueAt: Date, recurrence: RoutineSchedule? = nil, why: String = "", frameID: Int64? = nil, chatID: String? = nil, meetingID: String? = nil, taskID: TaskID? = nil) {
        self.title = title; self.dueAt = dueAt; self.recurrence = recurrence; self.why = why
        self.frameID = frameID; self.chatID = chatID; self.meetingID = meetingID; self.taskID = taskID
    }
}

extension Notification.Name {
    /// A reminder was added, changed or removed, so a list on screen and the scheduler's next wake may need to change.
    public static let rickRemindersChanged = Notification.Name("RickRemindersChanged")
}

/// Rick's reminders. Surfacing one is claimed in the same write that marks it, so no restart, wake or race shows it twice.
public actor ReminderStore {
    public static let maxLive = 2_000
    public static let keptEndedLimit = 500
    public static let maxTitle = 200, maxWhy = 500

    /// Which part of the list a page reads. `due` and `upcoming` split live reminders at `now`; `finished` is done and dismissed ones.
    public enum Scope: Sendable { case due, upcoming, finished }

    private let writer: any DatabaseWriter

    public init(database: RickDatabase) { writer = database.writer }

    static func install(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE reminders (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                due_at DATETIME NOT NULL,
                recurrence_json TEXT,
                why TEXT NOT NULL,
                frame_id INTEGER,
                chat_id TEXT,
                meeting_id TEXT,
                task_id TEXT,
                status TEXT NOT NULL,
                notified_at DATETIME,
                created_at DATETIME NOT NULL,
                completed_at DATETIME
            )
            """)
        try db.execute(sql: "CREATE INDEX reminders_live ON reminders (due_at) WHERE status IN ('open', 'snoozed')")
        try db.execute(sql: "CREATE INDEX reminders_unfired ON reminders (due_at) WHERE status IN ('open', 'snoozed') AND notified_at IS NULL")
        try db.execute(sql: "CREATE INDEX reminders_ended ON reminders (completed_at) WHERE status IN ('done', 'dismissed')")
    }

    // MARK: editing

    public static func validate(_ draft: ReminderDraft) throws {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maxTitle).contains(title.count), !title.contains(where: \.isNewline) else { throw RoutineError("A reminder title takes 1 to \(maxTitle) characters on one line.") }
        switch draft.recurrence {
        case .every?, .daily?: try draft.recurrence?.validate()
        case .once?: throw RoutineError("A repeating reminder takes an interval or a daily time.")
        case nil: break
        }
    }

    public func add(_ draft: ReminderDraft, now: Date = .now) async throws -> Reminder {
        try Self.validate(draft)
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines), why = String(draft.why.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxWhy))
        let recurrence = try draft.recurrence.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }
        let added = try await writer.shieldedWrite { db in
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM reminders WHERE status IN ('open', 'snoozed')")! < Self.maxLive else { throw RoutineError("Rick keeps at most \(Self.maxLive) open reminders. Finish or delete some first.") }
            let id = "rm_" + UUID().uuidString.prefix(8).lowercased()
            try db.execute(sql: """
                INSERT INTO reminders (id, title, due_at, recurrence_json, why, frame_id, chat_id, meeting_id, task_id, status, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', ?)
                """, arguments: [id, title, draft.dueAt, recurrence, why, draft.frameID, draft.chatID, draft.meetingID, draft.taskID, now])
            return try Self.fetch(db, id: id)!
        }
        announce()
        return added
    }

    /// Ends a reminder, or for a recurring one moves it to its next time and keeps it open. Returns the reminder as it is now, nil when there is none.
    @discardableResult
    public func complete(_ id: String, now: Date = .now, zone: TimeZone = .autoupdatingCurrent) async throws -> Reminder? {
        let result = try await writer.shieldedWrite { db -> Reminder? in
            guard let reminder = try Self.fetch(db, id: id), reminder.isLive else { return try Self.fetch(db, id: id) }
            if let next = reminder.recurrence?.next(after: max(now, reminder.dueAt), in: zone) {
                try db.execute(sql: "UPDATE reminders SET due_at = ?, status = 'open', notified_at = NULL, completed_at = ? WHERE id = ?", arguments: [next, now, id])
            } else {
                try db.execute(sql: "UPDATE reminders SET status = 'done', completed_at = ? WHERE id = ?", arguments: [now, id])
                try Self.prune(db)
            }
            return try Self.fetch(db, id: id)
        }
        announce()
        return result
    }

    /// Puts a live reminder off until `until`, and it is surfaced again then.
    public func snooze(_ id: String, until: Date) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE reminders SET due_at = ?, status = 'snoozed', notified_at = NULL WHERE id = ? AND status IN ('open', 'snoozed')", arguments: [until, id])
            guard db.changesCount == 1 else { throw RoutineError("No open reminder \(id).") }
        }
        announce()
    }

    /// Cancels a live reminder without doing it. Returns the reminder, nil when none was live.
    @discardableResult
    public func dismiss(_ id: String, now: Date = .now) async throws -> Reminder? {
        let result = try await writer.shieldedWrite { db -> Reminder? in
            try db.execute(sql: "UPDATE reminders SET status = 'dismissed', completed_at = ? WHERE id = ? AND status IN ('open', 'snoozed')", arguments: [now, id])
            guard db.changesCount == 1 else { return nil }
            try Self.prune(db)
            return try Self.fetch(db, id: id)
        }
        announce()
        return result
    }

    /// Removes a reminder for good, whatever its state. False when there was none.
    @discardableResult
    public func remove(_ id: String) async throws -> Bool {
        let removed = try await writer.shieldedWrite { db in
            try db.execute(sql: "DELETE FROM reminders WHERE id = ?", arguments: [id])
            return db.changesCount == 1
        }
        announce()
        return removed
    }

    // MARK: reading

    public func reminder(_ id: String) async throws -> Reminder? { try await writer.shieldedRead { db in try Self.fetch(db, id: id) } }

    /// A page of one scope, soonest first (newest first for `finished`). O(log n + offset + limit) on the scope's partial index.
    public func page(_ scope: Scope, now: Date = .now, limit: Int = 50, offset: Int = 0) async throws -> [Reminder] {
        let (clause, order, arguments): (String, String, StatementArguments) = switch scope {
        case .due: ("status IN ('open', 'snoozed') AND due_at <= ?", "due_at, id", [now])
        case .upcoming: ("status IN ('open', 'snoozed') AND due_at > ?", "due_at, id", [now])
        case .finished: ("status IN ('done', 'dismissed')", "completed_at DESC, id", [])
        }
        return try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: "SELECT * FROM reminders WHERE \(clause) ORDER BY \(order) LIMIT ? OFFSET ?", arguments: arguments + [max(limit, 0), max(offset, 0)]).compactMap(Self.readable)
        }
    }

    /// How many reminders each scope holds, for badges. Three index range counts.
    public func counts(now: Date = .now) async throws -> (due: Int, upcoming: Int, finished: Int) {
        try await writer.shieldedRead { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM reminders WHERE status IN ('open', 'snoozed') AND due_at <= ?) AS due,
                       (SELECT COUNT(*) FROM reminders WHERE status IN ('open', 'snoozed') AND due_at > ?) AS upcoming,
                       (SELECT COUNT(*) FROM reminders WHERE status IN ('done', 'dismissed')) AS finished
                """, arguments: [now, now])!
            return (row["due"], row["upcoming"], row["finished"])
        }
    }

    /// The soonest reminders still to come or to surface, for `list`. At most `limit` rows.
    public func live(limit: Int = 50) async throws -> [Reminder] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM reminders WHERE status IN ('open', 'snoozed') ORDER BY due_at, id LIMIT ?", arguments: [max(limit, 0)]).compactMap(Self.readable) }
    }

    // MARK: scheduling

    /// Marks every live reminder whose time has come as surfaced, and returns them soonest first. A reminder is returned by exactly one call.
    /// A snoozed one becomes open again. O(log n + limit) on `reminders_unfired`.
    public func claimDue(now: Date, limit: Int = 50) async throws -> [Reminder] {
        let claimed = try await writer.shieldedWrite { db -> [Reminder] in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM reminders WHERE status IN ('open', 'snoozed') AND notified_at IS NULL AND due_at <= ? ORDER BY due_at, id LIMIT ?", arguments: [now, max(limit, 0)])
            for id in ids { try db.execute(sql: "UPDATE reminders SET notified_at = ?, status = 'open' WHERE id = ?", arguments: [now, id]) }
            return try ids.compactMap { try Self.fetch(db, id: $0) }
        }
        if !claimed.isEmpty { NotificationCenter.default.post(name: .rickRemindersChanged, object: nil) }
        return claimed
    }

    /// When the earliest reminder still to be surfaced comes due, nil when none. O(log n).
    public func nextDue() async throws -> Date? {
        try await writer.shieldedRead { db in try Date.fetchOne(db, sql: "SELECT MIN(due_at) FROM reminders WHERE status IN ('open', 'snoozed') AND notified_at IS NULL") }
    }

    // MARK: rows

    /// Keeps the newest `keptEndedLimit` ended reminders.
    private static func prune(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM reminders WHERE status IN ('done', 'dismissed') AND rowid NOT IN (SELECT rowid FROM reminders WHERE status IN ('done', 'dismissed') ORDER BY completed_at DESC, rowid DESC LIMIT ?)", arguments: [keptEndedLimit])
    }

    private nonisolated func announce() { NotificationCenter.default.post(name: .rickRemindersChanged, object: nil); NotificationCenter.default.announceScheduleChange() }

    private static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = .sortedKeys; return encoder }()
    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()

    private static func fetch(_ db: Database, id: String) throws -> Reminder? {
        try Row.fetchOne(db, sql: "SELECT * FROM reminders WHERE id = ?", arguments: [id]).map(reminder)
    }

    /// A row that no longer decodes is skipped and logged, never fatal.
    private static func readable(_ row: Row) -> Reminder? {
        do { return try reminder(row) } catch { RickLog.error("Skipped unreadable reminder \(row["id"] as String): \(error.localizedDescription)"); return nil }
    }

    private static func reminder(_ row: Row) throws -> Reminder {
        Reminder(id: row["id"], title: row["title"], dueAt: row["due_at"], recurrence: try (row["recurrence_json"] as String?).map { try decoder.decode(RoutineSchedule.self, from: Data($0.utf8)) },
                 why: row["why"], frameID: row["frame_id"], chatID: row["chat_id"], meetingID: row["meeting_id"], taskID: row["task_id"], status: ReminderStatus(rawValue: row["status"]) ?? .dismissed,
                 notifiedAt: row["notified_at"], createdAt: row["created_at"], completedAt: row["completed_at"])
    }
}
