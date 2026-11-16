import Foundation
import GRDB
import RHome

/// The migration that makes reminders, timers and time follow-ups routines: it adds the columns a routine needs for them, copies their rows across in batches, and drops the old reminders table.
/// Ids are kept (`rm_` and `w_` stay what they were), so a meeting action item that points at a reminder still finds it. Safe to run on a database with no old rows, with only some of them, or twice.
enum RoutineMerge {
    /// Rows read and written per round trip, so a huge table is never held in memory at once.
    static let batch = 500
    private static let timerPrefix = "Timer: "

    static func run(in db: Database, system: TimeZone = .autoupdatingCurrent, now: Date = .now) throws {
        try addColumns(in: db)
        try endFinishedOnceRoutines(in: db)
        if try db.tableExists("reminders") {
            try copyReminders(in: db, system: system, now: now)
            try db.execute(sql: "DROP TABLE reminders")
        }
        if try db.tableExists("waits") { try copyFollowUps(in: db) }
    }

    private static func addColumns(in db: Database) throws {
        let have = Set(try db.columns(in: "routines").map(\.name))
        for (name, definition) in [("action", "TEXT NOT NULL DEFAULT 'prompt'"), ("status", "TEXT NOT NULL DEFAULT 'open'"), ("timer", "INTEGER NOT NULL DEFAULT 0"), ("notified_at", "DATETIME"),
                                   ("completed_at", "DATETIME"), ("chat_id", "TEXT"), ("meeting_id", "TEXT"), ("task_id", "TEXT")] where !have.contains(name) {
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN \(name) \(definition)")
        }
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_live ON routines (next_at, id) WHERE status IN ('open', 'snoozed')")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_awaiting ON routines (notified_at) WHERE notified_at IS NOT NULL AND status IN ('open', 'snoozed')")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_ended ON routines (completed_at) WHERE status IN ('done', 'dismissed')")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_follow_up ON routines (task_id) WHERE task_id IS NOT NULL AND status IN ('open', 'snoozed')")
    }

    /// A once routine that is on and has no next time has already run, so it is done.
    private static func endFinishedOnceRoutines(in db: Database) throws {
        try db.execute(sql: """
            UPDATE routines SET status = 'done', completed_at = COALESCE((SELECT MAX(started_at) FROM routine_runs WHERE routine_id = routines.id), updated_at)
            WHERE status = 'open' AND enabled = 1 AND next_at IS NULL AND json_extract(schedule_json, '$.once') IS NOT NULL
            """)
    }

    /// O(n) in `batch` rows at a time, by rowid.
    private static func copyReminders(in db: Database, system: TimeZone, now: Date) throws {
        var after: Int64 = 0
        while true {
            let rows = try Row.fetchAll(db, sql: "SELECT rowid AS position, * FROM reminders WHERE rowid > ? ORDER BY rowid LIMIT ?", arguments: [after, batch])
            guard let last = rows.last else { break }
            for row in rows {
                do { try insert(reminder: row, in: db, system: system, now: now) } catch let error as RowDecodingError { RickLog.error("Skipped unreadable reminder \(row["id"] as String? ?? "?"): \(error.localizedDescription)") }
            }
            after = last["position"]
        }
    }

    private static func insert(reminder row: Row, in db: Database, system: TimeZone, now: Date) throws {
        let id: String = try row.decode(forColumn: "id"), due: Date = try row.decode(forColumn: "due_at"), created: Date = try row.decode(forColumn: "created_at")
        let status: String = try row.decode(forColumn: "status"), notified: Date? = try row.decode(forColumn: "notified_at"), completed: Date? = try row.decode(forColumn: "completed_at")
        let recurrence = (row["recurrence_json"] as String?).flatMap { try? JSONDecoder.iso.decode(RoutineSchedule.self, from: Data($0.utf8)) }
        let live = status == "open" || status == "snoozed"
        let next: Date? = !live ? nil : notified == nil ? due : recurrence?.next(after: max(now, due), in: system)
        let schedule = recurrence == nil ? String(decoding: try RoutineStore.encoder.encode(RoutineSchedule.once(due)), as: UTF8.self) : try row.decode(forColumn: "recurrence_json") as String
        var title: String = try row.decode(forColumn: "title")
        let timer = title.hasPrefix(timerPrefix) && title.count > timerPrefix.count
        if timer { title.removeFirst(timerPrefix.count) }
        try db.execute(sql: """
            INSERT OR IGNORE INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, enabled, next_at, created_at, updated_at, action, status, timer, notified_at, completed_at, chat_id, meeting_id, task_id)
            VALUES (?, ?, ?, ?, NULL, ?, 'run', 1, ?, ?, ?, 'remind', ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, title, row["why"] as String? ?? "", schedule, system.identifier, next, created, completed ?? notified ?? created, status, timer, notified, completed,
                             row["chat_id"] as String?, row["meeting_id"] as String?, row["task_id"] as String?])
    }

    /// Pending time waits were follow-ups: each becomes a once prompt that continues the same task, linked to its chat. Ended ones were history nobody listed, so they are dropped.
    private static func copyFollowUps(in db: Database) throws {
        var after: Int64 = 0
        while true {
            let rows = try Row.fetchAll(db, sql: "SELECT rowid AS position, * FROM waits WHERE kind = 'time' AND rowid > ? ORDER BY rowid LIMIT ?", arguments: [after, batch])
            guard let last = rows.last else { break }
            for row in rows where row["state"] as String? == "pending" {
                do { try insert(followUp: row, in: db) } catch let error as RowDecodingError { RickLog.error("Skipped unreadable follow-up \(row["id"] as String? ?? "?"): \(error.localizedDescription)") }
            }
            after = last["position"]
        }
        try db.execute(sql: "DELETE FROM waits WHERE kind = 'time'")
    }

    private static func insert(followUp row: Row, in db: Database) throws {
        let specText: String = try row.decode(forColumn: "spec")
        let spec = (try? JSONSerialization.jsonObject(with: Data(specText.utf8))) as? [String: Any]
        // WaitSpec was written with a plain JSONEncoder, which stores a date as seconds since 2001-01-01.
        let due: Date = try (spec?["until"] as? Double).map(Date.init(timeIntervalSinceReferenceDate:)) ?? row.decode(forColumn: "deadline_at")
        let summary: String = try row.decode(forColumn: "summary")
        let note = String((spec?["text"] as? String ?? summary.replacingOccurrences(of: RoutineStore.followUpLabel, with: "", options: .anchored)).prefix(500))
        let name = String(note.prefix(RoutineStore.maxName)).split(whereSeparator: \.isNewline).first.map(String.init) ?? note
        let task: String = try row.decode(forColumn: "task_id"), created: Date = try row.decode(forColumn: "created_at")
        try db.execute(sql: """
            INSERT OR IGNORE INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, enabled, next_at, created_at, updated_at, action, status, chat_id, task_id)
            VALUES (?, ?, ?, ?, NULL, NULL, 'run', 1, ?, ?, ?, 'prompt', 'open', (SELECT conversation FROM tasks WHERE id = ?), ?)
            """, arguments: [try row.decode(forColumn: "id") as String, name.isEmpty ? "Follow-up" : name, note.isEmpty ? "Follow-up" : note, String(decoding: try RoutineStore.encoder.encode(RoutineSchedule.once(due)), as: UTF8.self), due, created, created, task, task])
    }
}

private extension JSONDecoder {
    static let iso: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()
}
