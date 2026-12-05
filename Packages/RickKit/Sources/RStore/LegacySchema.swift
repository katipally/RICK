import Foundation
import GRDB
import RHome

/// Frozen SQL of registered migrations whose stores are gone: a database that has not run those migrations yet still replays these steps, exactly as they first ran.
enum LegacySchema {
    static func installGoals(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE goals (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                why TEXT,
                target_at DATETIME,
                status TEXT NOT NULL,
                progress REAL NOT NULL DEFAULT 0,
                milestones_json TEXT NOT NULL DEFAULT '[]',
                cadence TEXT NOT NULL DEFAULT 'none',
                routine_id TEXT,
                links_json TEXT NOT NULL DEFAULT '[]',
                proposal_json TEXT,
                checked_at DATETIME,
                check_note TEXT,
                created_at DATETIME NOT NULL,
                updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX goals_status ON goals (status, target_at)")
    }
    // MARK: routines, retired by agenda_v1

    static func installRoutines(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE routines (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                prompt TEXT NOT NULL,
                schedule_json TEXT NOT NULL,
                zone TEXT,
                computed_zone TEXT,
                missed TEXT NOT NULL,
                check_json TEXT,
                check_state TEXT,
                enabled INTEGER NOT NULL,
                next_at DATETIME,
                created_at DATETIME NOT NULL,
                updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX routines_due ON routines (next_at) WHERE enabled = 1 AND next_at IS NOT NULL")
        try db.execute(sql: """
            CREATE TABLE routine_runs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                routine_id TEXT NOT NULL REFERENCES routines(id) ON DELETE CASCADE,
                slot_at DATETIME NOT NULL,
                started_at DATETIME NOT NULL,
                kind TEXT NOT NULL,
                note TEXT NOT NULL,
                task_id TEXT,
                UNIQUE (routine_id, slot_at)
            )
            """)
        try db.execute(sql: "CREATE INDEX routine_runs_task ON routine_runs (task_id) WHERE task_id IS NOT NULL")
    }

    static func indexRoutineZoneFollowers(in db: Database) throws {
        let follows = "enabled = 1 AND status = 'open' AND zone IS NULL AND repeating = 1 AND CASE WHEN json_valid(schedule_json) THEN json_extract(schedule_json, '$.every') IS NULL ELSE 1 END"
        try db.execute(sql: "ALTER TABLE routines ADD COLUMN repeating INTEGER GENERATED ALWAYS AS (CASE WHEN json_valid(schedule_json) THEN json_extract(schedule_json, '$.once') IS NULL ELSE 1 END) VIRTUAL")
        try db.execute(sql: "CREATE INDEX routines_following_zone ON routines (computed_zone) WHERE \(follows)")
    }

    static func addRoutineHeldOffline(in db: Database) throws {
        try db.execute(sql: "ALTER TABLE routines ADD COLUMN held_offline INTEGER NOT NULL DEFAULT 0")
    }

    static func addRoutineRunOptions(in db: Database) throws {
        for (name, definition) in [("options_json", "TEXT NOT NULL DEFAULT '{}'"), ("retry_next", "DATETIME"), ("retry_attempt", "INTEGER NOT NULL DEFAULT 0"), ("grants_hash", "TEXT")] {
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN \(name) \(definition)")
        }
        for (name, definition) in [("summary", "TEXT"), ("read", "INTEGER NOT NULL DEFAULT 1"), ("skip", "TEXT"), ("device", "TEXT"), ("verdict", "TEXT"), ("attempt", "INTEGER NOT NULL DEFAULT 0"), ("trigger_key", "TEXT")] {
            try db.execute(sql: "ALTER TABLE routine_runs ADD COLUMN \(name) \(definition)")
        }
        try db.execute(sql: "CREATE INDEX routine_runs_unread ON routine_runs (routine_id) WHERE read = 0 AND summary IS NOT NULL")
        try db.execute(sql: "CREATE UNIQUE INDEX routine_runs_trigger ON routine_runs (routine_id, trigger_key) WHERE trigger_key IS NOT NULL")
        try db.execute(sql: "UPDATE routines SET grants_hash = NULL")
    }

    static func addRoutineFileColumns(in db: Database) throws {
        for (name, definition) in [("file_path", "TEXT"), ("file_hash", "TEXT"), ("file_text", "TEXT"), ("file_summary", "TEXT"), ("proposed_text", "TEXT"), ("proposed_base", "TEXT"),
                                   ("proposed_at", "DATETIME"), ("proposed_handled_at", "DATETIME"), ("proposal_error", "TEXT")] {
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN \(name) \(definition)")
        }
        try db.execute(sql: "CREATE UNIQUE INDEX routines_file_path ON routines (file_path) WHERE file_path IS NOT NULL")
        try db.execute(sql: "ALTER TABLE routine_runs ADD COLUMN file_hash TEXT")
        try db.execute(sql: """
            CREATE TABLE routine_approvals (
                routine_id TEXT PRIMARY KEY REFERENCES routines(id) ON DELETE CASCADE,
                file_hash TEXT NOT NULL,
                commands_json TEXT NOT NULL,
                allow_json TEXT NOT NULL,
                ceiling TEXT NOT NULL,
                approved_at DATETIME NOT NULL,
                surface TEXT NOT NULL
            )
            """)
        try db.execute(sql: """
            CREATE TABLE routine_step_runs (
                run_id INTEGER PRIMARY KEY REFERENCES routine_runs(id) ON DELETE CASCADE,
                routine_id TEXT NOT NULL,
                task_id TEXT NOT NULL,
                file_hash TEXT NOT NULL,
                state TEXT NOT NULL,
                cursor INTEGER NOT NULL DEFAULT 0,
                outputs_json TEXT NOT NULL,
                awaiting_step TEXT,
                token TEXT UNIQUE,
                expires_at DATETIME,
                updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX routine_step_runs_awaiting ON routine_step_runs (expires_at) WHERE state = 'awaiting'")
        try db.execute(sql: "CREATE TABLE heartbeat_tasks (name TEXT PRIMARY KEY, last_run_at DATETIME NOT NULL) WITHOUT ROWID")
    }

    /// The stored shape of a routine schedule. Its `cron` case held the five-field text.
    private enum RoutineSchedule: Decodable {
        case every(seconds: Int), daily(hour: Int, minute: Int, weekdays: [Int]), once(Date), cron(String)

        /// The same instants as a `Cadence`, nil for cron.
        var cadence: Cadence? {
            switch self {
            case .every(let seconds): .every(seconds: seconds)
            case .daily(let hour, let minute, let weekdays): .daily(hour: hour, minute: minute, weekdays: weekdays)
            case .once(let date): .once(date)
            case .cron: nil
            }
        }
    }

    private static func schedule(_ json: String?) -> RoutineSchedule? { json.flatMap { try? AgendaStore.decoder.decode(RoutineSchedule.self, from: Data($0.utf8)) } }

    /// Reminders, timers and time follow-ups became routines: their columns are added, their rows copied in batches, and the old reminders table dropped. Ids are kept. Safe with no old rows or run twice.
    static func absorbRemindersAndFollowUps(in db: Database, system: TimeZone = .autoupdatingCurrent, now: Date = .now) throws {
        let have = Set(try db.columns(in: "routines").map(\.name))
        for (name, definition) in [("action", "TEXT NOT NULL DEFAULT 'prompt'"), ("status", "TEXT NOT NULL DEFAULT 'open'"), ("timer", "INTEGER NOT NULL DEFAULT 0"), ("notified_at", "DATETIME"),
                                   ("completed_at", "DATETIME"), ("chat_id", "TEXT"), ("meeting_id", "TEXT"), ("task_id", "TEXT")] where !have.contains(name) {
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN \(name) \(definition)")
        }
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_live ON routines (next_at, id) WHERE status IN ('open', 'snoozed')")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_awaiting ON routines (notified_at) WHERE notified_at IS NOT NULL AND status IN ('open', 'snoozed')")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_ended ON routines (completed_at) WHERE status IN ('done', 'dismissed')")
        try db.execute(sql: "CREATE INDEX IF NOT EXISTS routines_follow_up ON routines (task_id) WHERE task_id IS NOT NULL AND status IN ('open', 'snoozed')")
        try db.execute(sql: """
            UPDATE routines SET status = 'done', completed_at = COALESCE((SELECT MAX(started_at) FROM routine_runs WHERE routine_id = routines.id), updated_at)
            WHERE status = 'open' AND enabled = 1 AND next_at IS NULL AND json_extract(schedule_json, '$.once') IS NOT NULL
            """)
        if try db.tableExists("reminders") {
            try batches(db, "SELECT rowid AS position, * FROM reminders WHERE rowid > ? ORDER BY rowid LIMIT ?") { row in
                let id: String = try row.decode(forColumn: "id"), due: Date = try row.decode(forColumn: "due_at"), created: Date = try row.decode(forColumn: "created_at")
                let status: String = try row.decode(forColumn: "status"), notified: Date? = try row.decode(forColumn: "notified_at"), completed: Date? = try row.decode(forColumn: "completed_at")
                let recurrence = schedule(row["recurrence_json"])?.cadence
                let live = status == "open" || status == "snoozed"
                let next: Date? = !live ? nil : notified == nil ? due : recurrence?.next(after: max(now, due), in: system)
                let stored = recurrence == nil ? try AgendaStore.json(Cadence.once(due)) : try row.decode(forColumn: "recurrence_json") as String
                var title: String = try row.decode(forColumn: "title")
                let timer = title.hasPrefix("Timer: ") && title.count > 7
                if timer { title.removeFirst(7) }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, enabled, next_at, created_at, updated_at, action, status, timer, notified_at, completed_at, chat_id, meeting_id, task_id)
                    VALUES (?, ?, ?, ?, NULL, ?, 'run', 1, ?, ?, ?, 'remind', ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, title, row["why"] as String? ?? "", stored, system.identifier, next, created, completed ?? notified ?? created, status, timer, notified, completed,
                                     row["chat_id"] as String?, row["meeting_id"] as String?, row["task_id"] as String?])
            }
            try db.execute(sql: "DROP TABLE reminders")
        }
        guard try db.tableExists("waits") else { return }
        try batches(db, "SELECT rowid AS position, * FROM waits WHERE kind = 'time' AND rowid > ? ORDER BY rowid LIMIT ?") { row in
            guard row["state"] as String? == "pending" else { return }
            let spec = (try? JSONSerialization.jsonObject(with: Data((try row.decode(forColumn: "spec") as String).utf8))) as? [String: Any]
            // WaitSpec was written with a plain JSONEncoder, which stores a date as seconds since 2001-01-01.
            let due: Date = try (spec?["until"] as? Double).map(Date.init(timeIntervalSinceReferenceDate:)) ?? row.decode(forColumn: "deadline_at")
            let summary: String = try row.decode(forColumn: "summary")
            let note = String((spec?["text"] as? String ?? summary.replacingOccurrences(of: AgendaStore.followUpLabel, with: "", options: .anchored)).prefix(500))
            let name = String(note.prefix(80)).split(whereSeparator: \.isNewline).first.map(String.init) ?? note
            let task: String = try row.decode(forColumn: "task_id"), created: Date = try row.decode(forColumn: "created_at")
            try db.execute(sql: """
                INSERT OR IGNORE INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, enabled, next_at, created_at, updated_at, action, status, chat_id, task_id)
                VALUES (?, ?, ?, ?, NULL, NULL, 'run', 1, ?, ?, ?, 'prompt', 'open', (SELECT conversation FROM tasks WHERE id = ?), ?)
                """, arguments: [try row.decode(forColumn: "id") as String, name.isEmpty ? "Follow-up" : name, note.isEmpty ? "Follow-up" : note, try AgendaStore.json(Cadence.once(due)), due, created, created, task, task])
        }
        try db.execute(sql: "DELETE FROM waits WHERE kind = 'time'")
    }

    /// Rows of `sql` (which takes the last position and a limit) 500 at a time by rowid, so a huge table is never held at once. A row that cannot be read is logged and skipped. O(n).
    private static func batches(_ db: Database, _ sql: String, _ each: (Row) throws -> Void) throws {
        var after: Int64 = 0
        while true {
            let rows = try Row.fetchAll(db, sql: sql, arguments: [after, 500])
            guard let last = rows.last else { return }
            for row in rows {
                do { try each(row) } catch let error as RowDecodingError { RickLog.error("Skipped unreadable row \(row["id"] as String? ?? "?"): \(error.localizedDescription)") }
            }
            after = last["position"]
        }
    }

    // MARK: agenda_v1

    private static let agendaSynced = ["kind", "title", "note", "cadence_json", "zone", "active_start", "active_end", "check_json", "status", "next_at", "notified_at", "completed_at", "chat_id", "task_id",
                                       "outcome", "outcome_note", "outcome_at", "matter", "cost_usd", "created_at"]

    /// The agenda tables and their sync triggers, then every live routine moved in, then the routine tables dropped. Tolerant of a database that never had routines.
    static func installAgenda(in db: Database, system: TimeZone = .autoupdatingCurrent, now: Date = .now) throws {
        try db.execute(sql: """
            CREATE TABLE agenda (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL CHECK (kind IN ('reminder', 'timer', 'followUp', 'watch')),
                title TEXT NOT NULL,
                note TEXT NOT NULL DEFAULT '',
                cadence_json TEXT NOT NULL,
                zone TEXT,
                active_start INTEGER, active_end INTEGER,
                check_json TEXT, check_state TEXT,
                status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'paused', 'snoozed', 'done', 'dismissed')),
                next_at DATETIME, notified_at DATETIME, completed_at DATETIME,
                chat_id TEXT, task_id TEXT,
                outcome TEXT, outcome_note TEXT, outcome_at DATETIME,
                matter TEXT,
                cost_usd REAL NOT NULL DEFAULT 0,
                created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX agenda_due ON agenda (next_at) WHERE status IN ('open', 'snoozed') AND next_at IS NOT NULL")
        try db.execute(sql: """
            CREATE TABLE agenda_runs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                item_id TEXT NOT NULL REFERENCES agenda(id) ON DELETE CASCADE,
                slot_at DATETIME NOT NULL, attempt INTEGER NOT NULL DEFAULT 0,
                state TEXT NOT NULL CHECK (state IN ('claimed', 'running', 'finished', 'quiet', 'skipped', 'crashed')),
                started_at DATETIME NOT NULL, ended_at DATETIME,
                task_id TEXT, outcome TEXT, note TEXT NOT NULL DEFAULT '', cost_usd REAL NOT NULL DEFAULT 0,
                UNIQUE (item_id, slot_at, attempt)
            )
            """)
        try db.execute(sql: "CREATE INDEX agenda_runs_task ON agenda_runs (task_id) WHERE task_id IS NOT NULL")
        try db.execute(sql: "CREATE INDEX agenda_runs_open ON agenda_runs (item_id) WHERE state IN ('claimed', 'running')")
        try db.execute(sql: "CREATE INDEX agenda_follow_up ON agenda (task_id) WHERE task_id IS NOT NULL AND status IN ('open', 'snoozed')")
        let quiet = "(SELECT applying FROM sync_flag) = 0", changed = agendaSynced.map { "NEW.\($0) IS NOT OLD.\($0)" }.joined(separator: " OR ")
        // `check_state` is this device's last reading, so a write to it alone queues nothing.
        try db.execute(sql: "CREATE TRIGGER sync_agenda_ins AFTER INSERT ON agenda WHEN \(quiet) BEGIN \(SyncSchema.enqueue("Agenda", "'agenda-' || NEW.id")) END")
        try db.execute(sql: "CREATE TRIGGER sync_agenda_upd AFTER UPDATE ON agenda WHEN \(quiet) AND (\(changed)) BEGIN \(SyncSchema.enqueue("Agenda", "'agenda-' || NEW.id")) END")
        try db.execute(sql: "CREATE TRIGGER sync_agenda_del AFTER DELETE ON agenda WHEN \(quiet) BEGIN \(SyncSchema.enqueue("Agenda", "'agenda-' || OLD.id", op: "delete")) END")
        if try db.tableExists("routines") { try moveRoutines(in: db, system: system, now: now) }
        for table in ["routine_step_runs", "routine_approvals", "heartbeat_tasks", "routine_runs", "routines"] { try db.execute(sql: "DROP TABLE IF EXISTS \(table)") }
        try db.execute(sql: "DELETE FROM sync_outbox WHERE record_type IN ('Routine', 'RoutineRun')")
        try db.execute(sql: "DELETE FROM sync_record WHERE record_type IN ('Routine', 'RoutineRun')")
    }

    /// Live routines as agenda items, ids kept. O(n) in the routines, read 500 at a time.
    private static func moveRoutines(in db: Database, system: TimeZone, now: Date) throws {
        let have = Set(try db.columns(in: "routines").map(\.name))
        func column(_ name: String, _ fallback: String) -> String { have.contains(name) ? name : "\(fallback) AS \(name)" }
        let select = "SELECT rowid AS position, id, name, prompt, schedule_json, zone, enabled, next_at, created_at, \(column("action", "'prompt'")), \(column("status", "'open'")), \(column("timer", "0")), "
            + "\(column("notified_at", "NULL")), \(column("chat_id", "NULL")), \(column("task_id", "NULL")), \(column("options_json", "'{}'")) FROM routines WHERE rowid > ? ORDER BY rowid LIMIT ?"
        var counts: [String: Int] = [:]
        try batches(db, select) { row in
            let status: String = row["status"], options: String = row["options_json"]
            guard status == "open" || status == "snoozed" else { return }
            if (try? JSONSerialization.jsonObject(with: Data(options.utf8)) as? [String: Any])?["goalID"] is String { counts["dropped", default: 0] += 1; return }
            guard let old = schedule(row["schedule_json"]) else { counts["dropped", default: 0] += 1; return }
            let prompt: String = row["prompt"], task: String? = row["task_id"], zone = (row["zone"] as String?).flatMap(TimeZone.init(identifier:)) ?? system
            let kind: AgendaKind = row["action"] as String == "remind" ? (row["timer"] as Bool ? .timer : .reminder) : task != nil ? .followUp : .watch
            // A routine that ran a prompt on its own comes back as a paused watch, for the person to look over before it runs again.
            var note = prompt, cadence = old.cadence, next: Date? = row["next_at"]
            let live = row["enabled"] as Bool && kind != .watch
            if case .cron(let text) = old {
                let fields = text.split(separator: " ")
                let (hour, minute) = fields.count == 5 ? (Int(fields[1]).flatMap { $0 < 24 ? $0 : nil } ?? 9, Int(fields[0]).flatMap { $0 < 60 ? $0 : nil } ?? 0) : (9, 0)
                cadence = .daily(hour: hour, minute: minute, weekdays: [])
                next = cadence?.next(after: now, in: zone)
                note = "Was a routine file schedule: \(text)\n\n" + prompt
            }
            guard let cadence else { return }
            let stored = kind == .watch ? Self.watchCadence(cadence) : cadence
            try db.execute(sql: """
                INSERT OR IGNORE INTO agenda (id, kind, title, note, cadence_json, zone, status, next_at, notified_at, chat_id, task_id, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [row["id"] as String, kind.rawValue, String((row["name"] as String).prefix(kind == .watch ? 80 : 200)), note, try AgendaStore.json(stored), row["zone"] as String?,
                                 live ? status : "paused", next, row["notified_at"] as Date?, row["chat_id"] as String?, task, row["created_at"] as Date, now])
            counts[kind.rawValue, default: 0] += 1
        }
        RickLog.info("Moved routines to the agenda: " + (counts.isEmpty ? "none" : counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")))
    }

    /// A watch checks at most every 15 minutes; a faster routine interval is slowed to that.
    private static func watchCadence(_ cadence: Cadence) -> Cadence {
        if case .every(let seconds) = cadence, seconds < Cadence.minimumWatchInterval { return .every(seconds: Cadence.minimumWatchInterval) }
        return cadence
    }
}
