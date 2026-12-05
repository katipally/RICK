import Foundation
import GRDB
import RHome

public final class RickDatabase: Sendable {
    public let writer: any DatabaseWriter
    public var reader: any DatabaseReader { writer }
    /// Launch migrations wait synchronously on the database queue, so it runs at user-initiated, never lower; store reads and writes are async and do not block callers.
    static var configuration: Configuration {
        var configuration = Configuration()
        configuration.qos = .userInitiated
        // WAL stays crash-safe under NORMAL; only the last commits can be lost on power failure, never the file.
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            #if os(iOS)
            // The WAL stays under 6 MiB after a checkpoint. `auto_vacuum` only takes effect on a file made with it, and must run before the first table exists. A pool's reader connections are read-only and refuse it.
            try db.execute(sql: "PRAGMA journal_size_limit = 6291456")
            if !db.configuration.readonly { try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL") }
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 1000")
            #endif
            // A connection runs one statement at a time, so one open span per connection pairs each start with its profile event.
            var open: Perf.Token?
            db.trace(options: [.statement, .profile]) { event in
                switch event {
                case .statement: open = Perf.begin(.dbStatement)
                case .profile(let statement, _): if let token = open { Perf.end(token, "sql=\(statement.sql)"); open = nil }
                }
            }
        }
        // The CLI and the app write the same file; wait for the other writer instead of failing with SQLITE_BUSY.
        configuration.busyMode = .timeout(10)
        return configuration
    }
    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator().migrate(writer)
    }
    /// GRDB's blocking calls would stall a cooperative-pool thread, so opening and migrating run on a plain dispatch thread.
    public static func open(directory: URL) async throws -> RickDatabase {
        try await offCooperativePool {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent(RickHome.databaseName).path
            do {
                return try RickDatabase(writer: DatabasePool(path: path, configuration: configuration))
            } catch let error as DatabaseError where [.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode) {
                RickHome.setAsideCorruptDatabase(atPath: path)
                return try RickDatabase(writer: DatabasePool(path: path, configuration: configuration))
            }
        }
    }
    public static func inMemory() throws -> RickDatabase { try RickDatabase(writer: DatabaseQueue(configuration: configuration)) }
    /// Lets SQLite refresh the planner's statistics for tables that changed a lot; it does nothing when none did. The app runs it daily.
    public func optimize() async { await Task(priority: .utility) { try? await writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA optimize") } }.value }
    /// After this every store call throws instead of writing, so nothing can recreate files once the data folder is erased.
    public func close() async throws { try await Self.offCooperativePool { [writer] in try writer.close() } }
    /// Runs blocking work on a dispatch thread, because GRDB's synchronous API called on a cooperative-pool thread blocks it and forces a sync hop.
    static func offCooperativePool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }
    static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_chat") { db in
            try db.create(table: "session") { t in
                t.primaryKey("id", .text)
                t.column("created_at", .datetime).notNull()
                t.column("archived_at", .datetime)
            }
            try db.create(table: "segment") { t in
                t.primaryKey("id", .text)
                t.column("session_id", .text).notNull()
                    .references("session", onDelete: .cascade)
                t.column("started_at", .datetime).notNull()
                t.column("ended_at", .datetime)
                t.column("title", .text)
                t.column("summary", .text)
                t.column("close_reason", .text) // idle | topic_shift | manual | shutdown
            }
            try db.create(table: "message") { t in
                t.primaryKey("id", .text)
                t.column("segment_id", .text).notNull()
                    .references("segment", onDelete: .cascade)
                t.column("seq", .integer).notNull()
                t.column("role", .text).notNull() // user | assistant | system | tool
                t.column("status", .text).notNull() // streaming | complete | aborted | error
                t.column("content_json", .text).notNull()
                t.column("run_id", .text)
                t.column("model", .text)
                t.column("provider", .text)
                t.column("input_tokens", .integer)
                t.column("output_tokens", .integer)
                t.column("created_at", .datetime).notNull()
                t.column("active", .boolean).notNull().defaults(to: true)
                t.column("kind", .text).notNull().defaults(to: "chat")
                t.uniqueKey(["segment_id", "seq"])
            }
            try db.create(table: "setting") { t in
                t.primaryKey("key", .text)
                t.column("value_json", .text).notNull()
            }

        }
        migrator.registerMigration("v2_apple_local_only") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS provider_account")
            try db.execute(sql: "DELETE FROM setting WHERE key IN ('chat_model', 'role_assignments')")
        }
        migrator.registerMigration("v3_drop_setting") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS setting")
        }
        migrator.registerMigration("v4_history") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN preview TEXT NOT NULL DEFAULT ''")
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN message_count INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN last_activity_at DATETIME")
            try db.execute(sql: """
                UPDATE segment SET
                    message_count = (SELECT COUNT(*) FROM message WHERE segment_id = segment.id AND active = 1),
                    last_activity_at = COALESCE((SELECT MAX(created_at) FROM message WHERE segment_id = segment.id), started_at)
                """)
            for segment in try String.fetchAll(db, sql: "SELECT id FROM segment") {
                let rows = try String.fetchCursor(db, sql: "SELECT content_json FROM message WHERE segment_id = ? AND active = 1 AND role = 'user' ORDER BY seq", arguments: [segment])
                while let json = try rows.next() {
                    let preview = previewText(json)
                    if preview.isEmpty { continue }
                    try db.execute(sql: "UPDATE segment SET preview = ? WHERE id = ?", arguments: [preview, segment])
                    break
                }
            }
            try db.execute(sql: "CREATE INDEX segment_activity ON segment (last_activity_at DESC, id DESC)")
            try db.execute(sql: """
                CREATE TABLE attachment_ref (
                    message_id TEXT NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    file TEXT NOT NULL,
                    PRIMARY KEY (message_id, file)
                ) WITHOUT ROWID
                """)
            try db.execute(sql: "CREATE INDEX attachment_ref_file ON attachment_ref (file)")
            try db.execute(sql: "DELETE FROM session WHERE NOT EXISTS (SELECT 1 FROM segment WHERE segment.session_id = session.id)")
        }
        migrator.registerMigration("v5_search") { db in try MessageSearch.install(in: db) }
        migrator.registerMigration("v6_tasks") { db in
            try db.execute(sql: """
                CREATE TABLE tasks (
                    id TEXT PRIMARY KEY,
                    origin TEXT NOT NULL,
                    goal TEXT NOT NULL,
                    status TEXT NOT NULL,
                    outcome TEXT,
                    progress TEXT NOT NULL,
                    report TEXT NOT NULL,
                    attempts INTEGER NOT NULL,
                    restarts INTEGER NOT NULL,
                    pending_tool TEXT,
                    outward_at DATETIME,
                    verification_json TEXT,
                    last_seq INTEGER NOT NULL,
                    created_at DATETIME NOT NULL,
                    updated_at DATETIME NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX tasks_updated ON tasks (updated_at DESC, id DESC)")
            try db.execute(sql: "CREATE INDEX tasks_running ON tasks (status) WHERE status = 'running'")
            try db.execute(sql: """
                CREATE TABLE task_events (
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    seq INTEGER NOT NULL,
                    turn_id TEXT,
                    at DATETIME NOT NULL,
                    v INTEGER NOT NULL,
                    event_json TEXT NOT NULL,
                    PRIMARY KEY (task_id, seq)
                ) WITHOUT ROWID
                """)
        }
        migrator.registerMigration("v7_audit") { db in try AuditStore.install(in: db) }
        migrator.registerMigration("v8_engine_event_seq") { db in
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN event_count INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN pruned_through INTEGER NOT NULL DEFAULT 0")
            // -1 marks a task that already lost old events, until its retained events get their new numbers.
            try db.execute(sql: """
                UPDATE tasks SET pruned_through = CASE WHEN last_seq > (SELECT COUNT(*) FROM task_events WHERE task_id = tasks.id) THEN -1 ELSE 0 END
                """)
            try db.execute(sql: """
                CREATE TABLE task_events_global (
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    seq INTEGER NOT NULL,
                    turn_id TEXT,
                    at DATETIME NOT NULL,
                    v INTEGER NOT NULL,
                    event_json TEXT NOT NULL,
                    PRIMARY KEY (task_id, seq)
                ) WITHOUT ROWID
                """)
            try db.execute(sql: """
                INSERT INTO task_events_global (task_id, seq, turn_id, at, v, event_json)
                SELECT task_id, ROW_NUMBER() OVER (ORDER BY at, task_id, seq), turn_id, at, v, event_json FROM task_events
                """)
            try db.execute(sql: "DROP TABLE task_events")
            try db.execute(sql: "ALTER TABLE task_events_global RENAME TO task_events")
            try db.execute(sql: "CREATE UNIQUE INDEX task_events_seq ON task_events (seq)")
            try db.execute(sql: """
                UPDATE tasks SET last_seq = COALESCE((SELECT MAX(seq) FROM task_events WHERE task_id = tasks.id), 0),
                    event_count = (SELECT COUNT(*) FROM task_events WHERE task_id = tasks.id),
                    pruned_through = CASE WHEN pruned_through = -1 THEN COALESCE((SELECT MIN(seq) FROM task_events WHERE task_id = tasks.id), 1) ELSE 0 END
                """)
            try db.execute(sql: "CREATE TABLE event_clock (last_seq INTEGER NOT NULL, pruned_through INTEGER NOT NULL)")
            try db.execute(sql: "INSERT INTO event_clock SELECT COALESCE(MAX(seq), 0), (SELECT COALESCE(MAX(pruned_through), 0) FROM tasks) FROM task_events")
        }
        migrator.registerMigration("v9_task_tombstones") { db in
            try db.execute(sql: "CREATE TABLE task_tombstones (id TEXT PRIMARY KEY)")
        }
        migrator.registerMigration("v10_task_tree") { db in
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN parent_id TEXT")
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN root_id TEXT")
            try db.execute(sql: "CREATE INDEX tasks_parent ON tasks (parent_id) WHERE parent_id IS NOT NULL")
        }
        migrator.registerMigration("v11_routines_waits") { db in
            try LegacySchema.installRoutines(in: db)
            try WaitStore.install(in: db)
        }
        migrator.registerMigration("v12_tasks_approving") { db in
            try db.execute(sql: "CREATE INDEX tasks_approving ON tasks (status) WHERE status = 'needsApproval'")
        }
        migrator.registerMigration("v13_maintenance") { db in
            try db.execute(sql: "CREATE TABLE maintenance (name TEXT PRIMARY KEY) WITHOUT ROWID")
        }
        migrator.registerMigration("v14_search_settled") { db in try MessageSearch.indexOnceSettled(in: db) }
        migrator.registerMigration("v15_conversation_source") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN source TEXT NOT NULL DEFAULT 'notch'")
        }
        migrator.registerMigration("v16_task_conversation") { db in
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN conversation TEXT")
        }
        migrator.registerMigration("v17_audit_retention") { db in try AuditStore.installRetention(in: db) }
        migrator.registerMigration("v18_message_memory") { db in
            try db.execute(sql: """
                CREATE TABLE message_memory (
                    message_id TEXT NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    fact_id TEXT NOT NULL,
                    text TEXT NOT NULL,
                    recalled BOOLEAN NOT NULL,
                    PRIMARY KEY (message_id, fact_id)
                )
                """)
        }
        migrator.registerMigration("v19_message_memory_fact") { db in
            try db.execute(sql: "CREATE INDEX message_memory_fact ON message_memory(fact_id)")
        }
        migrator.registerMigration("v20_task_target") { db in
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN target TEXT")
        }
        migrator.registerMigration("v22_drop_task_target") { db in
            try db.alter(table: "tasks") { $0.drop(column: "target") }
        }
        migrator.registerMigration("segment_day_and_side_chats") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN day TEXT")
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN side BOOLEAN NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN pinned_facts TEXT NOT NULL DEFAULT '[]'")
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN archived BOOLEAN NOT NULL DEFAULT 0")
            try db.execute(sql: "CREATE INDEX segment_day ON segment (day, started_at) WHERE day IS NOT NULL AND side = 0")
            try db.execute(sql: "CREATE INDEX segment_side ON segment (last_activity_at) WHERE side = 1")
        }
        migrator.registerMigration("routine_approval_grants") { db in
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN grants_json TEXT NOT NULL DEFAULT '[]'")
        }
        migrator.registerMigration("crew_task_role") { db in
            try db.execute(sql: "ALTER TABLE tasks ADD COLUMN role TEXT")
            try db.execute(sql: "CREATE INDEX tasks_root ON tasks (root_id) WHERE root_id IS NOT NULL")
        }
        migrator.registerMigration("routines_absorb_reminders_follow_ups") { db in try LegacySchema.absorbRemindersAndFollowUps(in: db) }
        migrator.registerMigration("routines_zone_index") { db in try LegacySchema.indexRoutineZoneFollowers(in: db) }
        migrator.registerMigration("message_turn_context") { db in
            try db.execute(sql: "ALTER TABLE message ADD COLUMN context TEXT")
        }
        migrator.registerMigration("segment_memory") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN memory TEXT")
        }
        migrator.registerMigration("segment_parent") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN parent_id TEXT")
            try db.execute(sql: "CREATE INDEX segment_parent ON segment (parent_id) WHERE parent_id IS NOT NULL")
        }
        migrator.registerMigration("task_ledger") { db in
            for column in ["title", "done_when", "waiting_on", "key"] { try db.execute(sql: "ALTER TABLE tasks ADD COLUMN \(column) TEXT") }
            try db.execute(sql: "CREATE INDEX tasks_open ON tasks (updated_at DESC) WHERE status IN ('queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused')")
            try db.execute(sql: "CREATE INDEX tasks_key ON tasks (key) WHERE key IS NOT NULL")
        }
        migrator.registerMigration("segment_fold") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN fold_json TEXT")
        }
        migrator.registerMigration("message_via") { db in
            try db.execute(sql: """
                CREATE TABLE message_via (
                    message_id TEXT PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
                    channel TEXT NOT NULL
                )
                """)
        }
        migrator.registerMigration("routine_held_offline") { db in try LegacySchema.addRoutineHeldOffline(in: db) }
        migrator.registerMigration("sync_v1") { try SyncSchema.install(in: $0) }
        migrator.registerMigration("work_v1") { try WorkSchema.install(in: $0) }
        migrator.registerMigration("telegram_turns_are_chat_turns") { db in
            try db.execute(sql: "UPDATE tasks SET origin = 'chat' WHERE origin = 'telegram'")
        }
        migrator.registerMigration("message_streaming_index") { db in
            // The launch recovery looks for replies a crash left streaming; without this it reads every message ever stored.
            try db.execute(sql: "CREATE INDEX message_streaming ON message (id) WHERE status = 'streaming'")
        }
        migrator.registerMigration("message_reply_to") { db in
            try db.execute(sql: "ALTER TABLE message ADD COLUMN reply_to_id TEXT")
        }
        migrator.registerMigration("message_reaction") { db in
            // A cleared reaction stays as a row with an empty emoji, so the clear wins a merge against an older reaction made on another device.
            try db.execute(sql: """
                CREATE TABLE message_reaction (
                    message_id TEXT NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    actor TEXT NOT NULL CHECK (actor IN ('rick', 'user')),
                    emoji TEXT NOT NULL,
                    updated_at INTEGER NOT NULL,
                    PRIMARY KEY (message_id, actor)
                )
                """)
            try SyncSchema.installReactionTriggers(in: db)
        }
        migrator.registerMigration("approval_prompt_scopes") { db in
            try db.execute(sql: "ALTER TABLE approval_prompt ADD COLUMN scopes TEXT")
        }
        migrator.registerMigration("message_rating") { db in
            // A cleared rating stays as a row with value 0, so the clear wins a merge against an older rating made on another device.
            try db.execute(sql: """
                CREATE TABLE message_rating (
                    message_id TEXT PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
                    value INTEGER NOT NULL CHECK (value IN (-1, 0, 1)),
                    reason TEXT,
                    updated_at INTEGER NOT NULL
                )
                """)
            try SyncSchema.installRatingTriggers(in: db)
        }
        migrator.registerMigration("goals_v1") { db in
            try LegacySchema.installGoals(in: db)
            try SyncSchema.installGoalTriggers(in: db)
        }
        migrator.registerMigration("browser_data_v1") { try BrowserDataStore.install(in: $0) }
        migrator.registerMigration("chat_v2_segment_pinned") { db in
            try db.execute(sql: "ALTER TABLE segment ADD COLUMN pinned BOOLEAN NOT NULL DEFAULT 0")
            try SyncSchema.installSegmentPinned(in: db)
        }
        migrator.registerMigration("phone_surfaces_quick_replies") { db in
            try db.execute(sql: "ALTER TABLE message ADD COLUMN quick_replies TEXT")
        }
        migrator.registerMigration("routines_v2_options") { db in
            try LegacySchema.addRoutineRunOptions(in: db)
            try SyncSchema.installRunOptionTriggers(in: db)
        }
        migrator.registerMigration("review_fix_ask_every_time") { db in
            try db.execute(sql: "ALTER TABLE approval_prompt ADD COLUMN ask_every_time INTEGER NOT NULL DEFAULT 0")
        }
        migrator.registerMigration("sync_outbox_delete_then_insert") { try SyncSchema.installDeleteThenInsertEnqueue(in: $0) }
        migrator.registerMigration("presence_is_a_rowid_table") { try WorkSchema.rebuildPresence(in: $0) }
        migrator.registerMigration("message_active_indexes") { db in
            // The count of a chat's active messages reads only this index, and the newest message time reads the second.
            try db.execute(sql: "CREATE INDEX message_active_seq ON message (segment_id, seq) WHERE active = 1")
            try db.execute(sql: "CREATE INDEX message_segment_created ON message (segment_id, created_at)")
        }
        migrator.registerMigration("message_search_insert_settled") { db in try MessageSearch.indexInsertOnceSettled(in: db) }
        migrator.registerMigration("sync_blob_pending_index") { db in
            try db.execute(sql: "CREATE INDEX sync_blob_pending ON sync_blob (file) WHERE state = 'pending'")
        }
        migrator.registerMigration("work_snapshot_indexes") { db in
            try db.execute(sql: "CREATE INDEX mac_task_engine ON mac_task (engine_task) WHERE engine_task IS NOT NULL")
            try db.execute(sql: "CREATE INDEX approval_prompt_created ON approval_prompt (created_at)")
        }
        migrator.registerMigration("routine_files_v1") { db in
            try LegacySchema.addRoutineFileColumns(in: db)
            try SyncSchema.installRoutineFileTriggers(in: db)
        }
        migrator.registerMigration("goals_retired") { db in
            // Dropping the table drops its sync triggers too, so nothing new is queued for a goal.
            try db.execute(sql: "DROP TABLE IF EXISTS goals")
            try db.execute(sql: "DELETE FROM sync_outbox WHERE record_type = 'Goal'")
            try db.execute(sql: "DELETE FROM sync_record WHERE record_type = 'Goal'")
        }
        migrator.registerMigration("agenda_v1") { db in try LegacySchema.installAgenda(in: db) }
        migrator.registerMigration("presence_hold_reason") { db in
            try db.execute(sql: "ALTER TABLE presence ADD COLUMN hold_reason TEXT")
            try db.execute(sql: "ALTER TABLE presence ADD COLUMN hold_until DATETIME")
            try db.execute(sql: "ALTER TABLE presence ADD COLUMN learned_through DATETIME")
        }
        migrator.registerMigration("mac_connections") { db in
            // A rowid table, so a GRDB observation sees a Mac's snapshot arrive (see `WorkSchema.presence`).
            try db.execute(sql: "CREATE TABLE mac_connections (device TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        }
        return migrator
    }
}

extension DatabaseReader {
    /// GRDB's async access throws once the calling task is cancelled. A store call made while a task winds down, such as recording that it was cancelled, must still land.
    func shieldedRead<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T { try await withTaskCancellationShield { try await read(value) } }
}

extension DatabaseWriter {
    func shieldedWrite<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        do { return try await withTaskCancellationShield { try await write(updates) } } catch { throw Self.userFacing(error) }
    }

    /// A write whose out-of-space or database-busy failure reads as `DiskFullError` or `DatabaseBusyError` instead of a SQLite code.
    public func mappedWrite<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        do { return try await write(updates) } catch { throw Self.userFacing(error) }
    }

    private static func userFacing(_ error: any Error) -> any Error {
        switch (error as? DatabaseError)?.resultCode {
        case .SQLITE_BUSY, .SQLITE_LOCKED: return DatabaseBusyError()
        case .SQLITE_FULL: return DiskFullError(saving: "your data")
        default: return DiskFull.matches(error) ? DiskFullError(saving: "your data") : error
        }
    }
}

/// Another process held the database past the busy timeout, which is transient, unlike the SQLite message it replaces.
public struct DatabaseBusyError: LocalizedError {
    public var errorDescription: String? { "Rick's database is busy in another process. Try again in a moment." }
}
