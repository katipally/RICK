import Foundation
import GRDB

/// The local side of iCloud sync: what is waiting to be sent, what CloudKit last said about each record, and the triggers that notice a change.
/// Existing tables are only watched by triggers, except the two `routines` columns a phone-side "Run now" needs. A Mac that never signs in
/// only pays one indexed upsert per chat write.
public enum SyncSchema {
    public static func install(in db: Database) throws {
        for sql in tables { try db.execute(sql: sql) }
        try db.execute(sql: "ALTER TABLE routines ADD COLUMN run_requested_at DATETIME")
        try db.execute(sql: "ALTER TABLE routines ADD COLUMN run_handled_at DATETIME")
        // Made here so a reader can never meet a database without one; it is never synced.
        try db.execute(sql: "INSERT INTO sync_state (key, value) VALUES ('device_id', ?)", arguments: [Data(UUID().uuidString.utf8)])
        for sql in triggers { try db.execute(sql: sql) }
    }

    /// A reaction change re-sends the message record that carries it. There is no delete trigger: a cleared reaction is a row with an empty emoji, and a delete cascading from a removed message must not undo that message's queued delete.
    public static func installReactionTriggers(in db: Database) throws {
        let name = "'msg-' || NEW.message_id"
        try db.execute(sql: trigger("sync_message_reaction_ins", "INSERT", on: "message_reaction", enqueue("Message", name)))
        try db.execute(sql: trigger("sync_message_reaction_upd", "UPDATE", on: "message_reaction", enqueue("Message", name)))
    }

    /// A rating change re-sends the message record that carries it. As with reactions there is no delete trigger.
    public static func installRatingTriggers(in db: Database) throws {
        let name = "'msg-' || NEW.message_id"
        try db.execute(sql: trigger("sync_message_rating_ins", "INSERT", on: "message_rating", enqueue("Message", name)))
        try db.execute(sql: trigger("sync_message_rating_upd", "UPDATE", on: "message_rating", enqueue("Message", name)))
    }

    /// A goal is one record, sent whole on every change.
    public static func installGoalTriggers(in db: Database) throws {
        try db.execute(sql: trigger("sync_goal_ins", "INSERT", on: "goals", enqueue("Goal", "'goal-' || NEW.id")))
        try db.execute(sql: trigger("sync_goal_upd", "UPDATE", on: "goals", enqueue("Goal", "'goal-' || NEW.id")))
        try db.execute(sql: trigger("sync_goal_del", "DELETE", on: "goals", enqueue("Goal", "'goal-' || OLD.id", op: "delete")))
    }

    private static let routineName = "'rt-' || NEW.id"
    private static let routineColumns = ["name", "prompt", "schedule_json", "zone", "computed_zone", "missed", "check_json", "check_state", "enabled", "next_at", "grants_json",
                                         "action", "status", "timer", "notified_at", "completed_at", "chat_id", "task_id", "run_requested_at", "run_handled_at"]
    // The routine definition has one clock, moved only by an edit to one of these, so a bookkeeping write to `updated_at`, `next_at` or `status` cannot make it lose a merge.
    private static let definitionColumns = ["name", "prompt", "schedule_json", "zone", "missed", "check_json", "enabled", "grants_json", "action", "timer", "chat_id", "task_id"]

    // Never `held_offline`, `meeting_id` or `updated_at` alone: they are device-local or follow a column listed here.
    private static func routineUpdateTrigger(columns: [String]) -> String {
        trigger("sync_routine_upd", "UPDATE OF \(columns.joined(separator: ", "))", on: "routines", enqueue("Routine", routineName))
    }

    private static func routineDefinitionTrigger(columns: [String]) -> String {
        let edited = columns.map { "NEW.\($0) IS NOT OLD.\($0)" }.joined(separator: " OR ")
        return trigger("sync_routine_definition", "UPDATE OF \(columns.joined(separator: ", "))", on: "routines", also: "(\(edited))", """
            INSERT OR IGNORE INTO sync_record (record_type, record_name) VALUES ('Routine', \(routineName));
            UPDATE sync_record SET clocks = json_set(COALESCE(clocks, '{}'), '$.definition', \(nowMs)) WHERE record_type = 'Routine' AND record_name = \(routineName);
            """)
    }

    private static let runName = "'run-' || NEW.routine_id || '-' || strftime('%s', NEW.slot_at)"

    /// Run options join the routine definition; `retry_next` and `retry_attempt` follow the Mac's scheduling and sync with its other bookkeeping, and a run row now re-sends when its result,
    /// read mark or claim changes. The triggers are rebuilt because SQLite cannot add a column to one.
    public static func installRunOptionTriggers(in db: Database) throws {
        for name in ["sync_routine_upd", "sync_routine_definition"] { try db.execute(sql: "DROP TRIGGER \(name)") }
        try db.execute(sql: routineUpdateTrigger(columns: routineColumns + ["options_json", "retry_next", "retry_attempt"]))
        try db.execute(sql: routineDefinitionTrigger(columns: definitionColumns + ["options_json"]))
        try db.execute(sql: trigger("sync_routine_run_upd", "UPDATE OF kind, note, task_id, summary, read, skip, device, verdict, attempt", on: "routine_runs", enqueue("RoutineRun", runName)))
    }

    /// A routine's file, its summary and the phone's proposal for it re-send the record. The definition trigger does not watch them: the definition's own columns move when a file changes.
    public static func installRoutineFileTriggers(in db: Database) throws {
        try db.execute(sql: "DROP TRIGGER sync_routine_upd")
        try db.execute(sql: routineUpdateTrigger(columns: routineColumns + ["options_json", "retry_next", "retry_attempt", "file_path", "file_hash", "file_text", "file_summary",
                                                                               "proposed_text", "proposed_base", "proposed_at", "proposed_handled_at", "proposal_error"]))
    }

    private static let tables = [
        // The CloudKit system fields (the change tag lives in them) and the per-field merge clocks of one synced record.
        """
        CREATE TABLE sync_record (
            record_type TEXT NOT NULL, record_name TEXT NOT NULL,
            system_fields BLOB,
            clocks TEXT,
            PRIMARY KEY (record_type, record_name)) WITHOUT ROWID
        """,
        // Must stay a rowid table: SQLite's update hook, which the coordinator's observation rides on, is silent for WITHOUT ROWID tables.
        // One row per record, so a second edit replaces the first and the queue is bounded by the number of records.
        """
        CREATE TABLE sync_outbox (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            record_type TEXT NOT NULL, record_name TEXT NOT NULL,
            op TEXT NOT NULL CHECK (op IN ('save', 'delete')),
            queued_at DATETIME NOT NULL,
            UNIQUE (record_type, record_name))
        """,
        "CREATE INDEX sync_outbox_type ON sync_outbox (record_type, seq)",
        "CREATE TABLE sync_state (key TEXT PRIMARY KEY, value BLOB NOT NULL) WITHOUT ROWID",
        // 1 while a transaction applies what came from iCloud, so the triggers stay silent for it.
        "CREATE TABLE sync_flag (applying INTEGER NOT NULL)",
        "INSERT INTO sync_flag VALUES (0)",
        """
        CREATE TABLE sync_blob (
            file TEXT PRIMARY KEY, state TEXT NOT NULL CHECK (state IN ('pending', 'uploaded', 'remote')),
            bytes INTEGER NOT NULL DEFAULT 0, last_used REAL NOT NULL DEFAULT 0) WITHOUT ROWID
        """,
        "CREATE INDEX sync_blob_lru ON sync_blob (last_used) WHERE state = 'uploaded'",
        "CREATE TABLE sync_file (path TEXT PRIMARY KEY, mtime REAL NOT NULL, size INTEGER NOT NULL, sha TEXT NOT NULL) WITHOUT ROWID",
    ]

    private static let quiet = "(SELECT applying FROM sync_flag) = 0"
    private static let nowMs = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)"

    /// Delete then insert, never `INSERT OR REPLACE`: an upsert on the watched table overrides a trigger's conflict policy and the replace fails on the unique key. The new row also gets a newer `seq`, which `SyncOutbox.remove` relies on.
    static func enqueue(_ type: String, _ name: String, op: String = "save") -> String {
        """
        DELETE FROM sync_outbox WHERE record_type = '\(type)' AND record_name = \(name); \
        INSERT INTO sync_outbox (record_type, record_name, op, queued_at) VALUES ('\(type)', \(name), '\(op)', CURRENT_TIMESTAMP);
        """
    }

    /// Rebuilds every trigger that still queues with `INSERT OR REPLACE`, whatever its name or table. Idempotent: a trigger already in the new form is left alone. O(T) for T triggers.
    static func installDeleteThenInsertEnqueue(in db: Database) throws {
        let legacy = try NSRegularExpression(pattern: #"INSERT OR REPLACE INTO sync_outbox \(record_type, record_name, op, queued_at\) VALUES \('([^']*)', (.+?), '(save|delete)', CURRENT_TIMESTAMP\);"#)
        for row in try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND sql LIKE '%INSERT OR REPLACE INTO sync_outbox%'") {
            let name: String = row["name"], sql: String = row["sql"]
            var rebuilt = sql
            for match in legacy.matches(in: sql, range: NSRange(sql.startIndex..., in: sql)).reversed() {
                let part = { (i: Int) in String(sql[Range(match.range(at: i), in: sql)!]) }
                rebuilt.replaceSubrange(Range(match.range, in: sql)!, with: enqueue(part(1), part(2), op: part(3)))
            }
            try db.execute(sql: "DROP TRIGGER \(name)")
            try db.execute(sql: rebuilt)
        }
    }

    private static func trigger(_ name: String, _ event: String, on table: String, also condition: String? = nil, _ body: String) -> String {
        "CREATE TRIGGER \(name) AFTER \(event) ON \(table) WHEN \(quiet)\(condition.map { " AND " + $0 } ?? "") BEGIN \(body) END"
    }

    /// The segment columns whose edits merge field by field, with the record field each one is stored under.
    private static let v1SegmentClocks: [(column: String, key: String)] = [("title", "title"), ("summary", "summary"), ("pinned_facts", "pinnedFacts"), ("archived", "archived"), ("memory", "memory"), ("fold_json", "foldJson")]

    /// A field's clock moves only when its value did; the merge between devices takes the larger clock per field.
    private static func segmentUpdateTrigger(clocked: [(column: String, key: String)]) -> String {
        let segmentName = "'seg-' || NEW.id"
        let clocks = clocked.map { column, key in
            "'$.\(key)', CASE WHEN NEW.\(column) IS NOT OLD.\(column) THEN \(nowMs) ELSE COALESCE(json_extract(clocks, '$.\(key)'), 0) END"
        }.joined(separator: ", ")
        return trigger("sync_segment_upd", "UPDATE OF \(clocked.map(\.column).joined(separator: ", "))", on: "segment", """
            INSERT OR IGNORE INTO sync_record (record_type, record_name) VALUES ('Segment', \(segmentName));
            UPDATE sync_record SET clocks = json_set(COALESCE(clocks, '{}'), \(clocks)) WHERE record_type = 'Segment' AND record_name = \(segmentName);
            \(enqueue("Segment", segmentName))
            """)
    }

    /// Adds `pinned` to the fields a segment edit sends and clocks. Used by the `chat_v2_segment_pinned` migration, after the column exists.
    static func installSegmentPinned(in db: Database) throws {
        try db.execute(sql: "DROP TRIGGER sync_segment_upd")
        try db.execute(sql: segmentUpdateTrigger(clocked: v1SegmentClocks + [("pinned", "pinned")]))
    }

    /// A streaming reply checkpoints about once a second; it is queued when it settles, not on every checkpoint.
    private static let settled = "NEW.status <> 'streaming'"

    /// Each trigger is one indexed upsert, O(log Q) for Q queued records, and scans no table.
    private static var triggers: [String] {
        let segmentName = "'seg-' || NEW.id", messageName = "'msg-' || NEW.id"
        return [
            trigger("sync_segment_ins", "INSERT", on: "segment", enqueue("Segment", segmentName)),
            segmentUpdateTrigger(clocked: v1SegmentClocks),
            trigger("sync_segment_del", "DELETE", on: "segment", enqueue("Segment", "'seg-' || OLD.id", op: "delete")),
            trigger("sync_message_ins", "INSERT", on: "message", also: settled, enqueue("Message", messageName)),
            trigger("sync_message_upd", "UPDATE OF status, content_json, model, provider, input_tokens, output_tokens, context, active", on: "message", also: settled, enqueue("Message", messageName)),
            trigger("sync_message_del", "DELETE", on: "message", enqueue("Message", "'msg-' || OLD.id", op: "delete")),
            trigger("sync_message_via", "INSERT", on: "message_via", enqueue("Message", "'msg-' || NEW.message_id")),
            trigger("sync_message_memory_ins", "INSERT", on: "message_memory", enqueue("Message", "'msg-' || NEW.message_id")),
            trigger("sync_message_memory_upd", "UPDATE", on: "message_memory", enqueue("Message", "'msg-' || NEW.message_id")),
            trigger("sync_routine_ins", "INSERT", on: "routines", enqueue("Routine", routineName)),
            // Never `held_offline`, `meeting_id` or `updated_at` alone: they are device-local or follow a column listed here.
            routineUpdateTrigger(columns: routineColumns),
            routineDefinitionTrigger(columns: definitionColumns),
            trigger("sync_routine_del", "DELETE", on: "routines", enqueue("Routine", "'rt-' || OLD.id", op: "delete")),
            trigger("sync_routine_run_ins", "INSERT", on: "routine_runs", enqueue("RoutineRun", "'run-' || NEW.routine_id || '-' || strftime('%s', NEW.slot_at)")),
            trigger("sync_attachment_ins", "INSERT", on: "attachment_ref", "INSERT OR IGNORE INTO sync_blob (file, state) VALUES (NEW.file, 'pending');"),
        ]
    }
}
