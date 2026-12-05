import Foundation
import GRDB
import RHome
import Testing
@testable import RStore

@Test func theTasksTableHasNoTargetColumnAndKeepsItsRows() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "v20_task_target")
    try queue.write { try $0.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at, target) VALUES ('t1', 'chat', 'x', 'running', '', '', 0, 0, 0, 1, 1, 'old')") }
    try RickDatabase.migrator().migrate(queue)
    #expect(try queue.read { try $0.columns(in: "tasks").map(\.name) }.contains("target") == false)
    #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tasks") } == 1)
}

@Test func anUnreadableDatabaseIsSetAsideAndAFreshOneOpens() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(RickHome.databaseName)
    try Data(repeating: 0x41, count: 4096).write(to: file)
    let database = try await RickDatabase.open(directory: directory)
    try await database.close()
    let kept = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".corrupt-") }
    #expect(kept.count == 1)
}

@Test func aLegacyTelegramTurnBecomesAnOrdinaryChatTurn() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "work_v1")
    try queue.write { db in
        for (id, origin) in [("a", "telegram"), ("b", "notch-task")] {
            try db.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at) VALUES (?, ?, 'g', 'done', '', '', 0, 0, 0, 0, 0)", arguments: [id, origin])
        }
    }
    try RickDatabase.migrator().migrate(queue)
    #expect(try queue.read { try String.fetchAll($0, sql: "SELECT origin FROM tasks ORDER BY id") } == ["chat", "notch-task"])
}

private func columns(_ queue: DatabaseQueue, _ table: String) throws -> Set<String> { Set(try queue.read { try $0.columns(in: table).map(\.name) }) }

@Test func aSegmentFromBeforePinningOpensUnpinnedAndItsPinChangeIsQueuedForSync() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "browser_data_v1")
    #expect(try !columns(queue, "segment").contains("pinned"))
    try queue.write { db in
        try db.execute(sql: "INSERT INTO session (id, created_at) VALUES ('s', 0)")
        try db.execute(sql: "INSERT INTO segment (id, session_id, started_at, side) VALUES ('g', 's', 0, 1)")
    }
    try RickDatabase.migrator().migrate(queue)
    #expect(try queue.read { try Bool.fetchOne($0, sql: "SELECT pinned FROM segment WHERE id = 'g'") } == false)
    try queue.write { db in
        try db.execute(sql: "DELETE FROM sync_outbox")
        try db.execute(sql: "UPDATE segment SET pinned = 1 WHERE id = 'g'")
    }
    #expect(try queue.read { try String.fetchAll($0, sql: "SELECT record_name FROM sync_outbox WHERE record_type = 'Segment'") } == ["seg-g"])
}

@Test func aMessageFromBeforeQuickRepliesKeepsItsRowAndHasNone() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "chat_v2_segment_pinned")
    #expect(try !columns(queue, "message").contains("quick_replies"))
    try queue.write { db in
        try db.execute(sql: "INSERT INTO session (id, created_at) VALUES ('s', 0)")
        try db.execute(sql: "INSERT INTO segment (id, session_id, started_at) VALUES ('g', 's', 0)")
        try db.execute(sql: "INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at) VALUES ('m', 'g', 0, 'assistant', 'complete', '[]', 0)")
    }
    try RickDatabase.migrator().migrate(queue)
    #expect(try columns(queue, "message").contains("quick_replies"))
    #expect(try queue.read { try Bool.fetchOne($0, sql: "SELECT quick_replies IS NULL FROM message WHERE id = 'm'") } == true)
    #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message") } == 1)
}

@Test func aRoutineFromBeforeRunOptionsGetsEmptyOptionsAndItsRunsCountAsRead() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "phone_surfaces_quick_replies")
    #expect(try !columns(queue, "routines").contains("options_json") && !columns(queue, "routine_runs").contains("summary"))
    try queue.write { db in
        try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at) VALUES ('r', 'Digest', 'Read', '{}', 'run', 1, 0, 0)")
        try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES ('r', '2026-11-02 08:00:00', '2026-11-02 08:00:00', 'ran', 'ok')")
    }
    try RickDatabase.migrator().migrate(queue, upTo: "goals_retired")
    #expect(try columns(queue, "routines").isSuperset(of: ["options_json", "retry_next", "retry_attempt", "grants_hash"]))
    #expect(try columns(queue, "routine_runs").isSuperset(of: ["summary", "read", "skip", "device", "verdict", "attempt", "trigger_key"]))
    #expect(try queue.read { try String.fetchOne($0, sql: "SELECT options_json FROM routines") } == "{}")
    #expect(try queue.read { try Bool.fetchOne($0, sql: "SELECT retry_attempt = 0 AND grants_hash IS NULL FROM routines") } == true)
    #expect(try queue.read { try Bool.fetchOne($0, sql: "SELECT read = 1 AND summary IS NULL AND attempt = 0 FROM routine_runs") } == true, "an old run is never an unread result")
}

@Test func runOptionsAndRunResultsQueueTheirRecordsForSync() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "goals_retired")
    try queue.write { db in
        try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at) VALUES ('r', 'Digest', 'Read', '{}', 'run', 1, 0, 0)")
        try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES ('r', '2026-11-02 08:00:00', '2026-11-02 08:00:00', 'ran', 'ok')")
        try db.execute(sql: "DELETE FROM sync_outbox")
        try db.execute(sql: "UPDATE routines SET options_json = '{\"retries\":2}' WHERE id = 'r'")
    }
    #expect(try queue.read { try String.fetchAll($0, sql: "SELECT record_name FROM sync_outbox WHERE record_type = 'Routine'") } == ["rt-r"])
    try queue.write { db in
        try db.execute(sql: "DELETE FROM sync_outbox")
        try db.execute(sql: "UPDATE routine_runs SET summary = 'Nothing new', verdict = 'quiet', read = 0")
    }
    #expect(try queue.read { try String.fetchAll($0, sql: "SELECT record_name FROM sync_outbox WHERE record_type = 'RoutineRun'") } == ["run-r-1793606400"])
    let clocks = try queue.read { try String.fetchOne($0, sql: "SELECT clocks FROM sync_record WHERE record_type = 'Routine' AND record_name = 'rt-r'") }
    #expect(clocks?.contains("definition") == true, "options belong to the routine's definition, which merges as one field")
}

@Test func theRunUniquenessKeyAllowsOneRunPerTriggerAndManyWithout() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "goals_retired")
    try queue.write { db in
        try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at) VALUES ('r', 'Digest', 'Read', '{}', 'run', 1, 0, 0)")
        for minute in ["01", "02"] { try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES ('r', '2026-11-02 08:\(minute):00', '2026-11-02 08:00:00', 'ran', '')") }
        try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note, trigger_key) VALUES ('r', '2026-11-02 08:03:00', '2026-11-02 08:00:00', 'ran', '', 'mail-1')")
    }
    #expect(throws: DatabaseError.self) {
        try queue.write { try $0.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note, trigger_key) VALUES ('r', '2026-11-02 08:04:00', '2026-11-02 08:00:00', 'ran', '', 'mail-1')") }
    }
}

@Test func anApprovalFromBeforeAskEveryTimeIsNotOne() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "routines_v2_options")
    #expect(try !columns(queue, "approval_prompt").contains("ask_every_time"))
    let insert = "INSERT INTO approval_prompt (id, tool, action, summary, truncated, risk, device, device_name, expires_at, created_at, state) VALUES (?, 'shell', 'run', 'ls', 0, 'read', 'd', 'Mac', 0, 0, 'pending')"
    try queue.write { try $0.execute(sql: insert, arguments: ["old"]) }
    try RickDatabase.migrator().migrate(queue)
    try queue.write { try $0.execute(sql: insert, arguments: ["new"]) }
    #expect(try queue.read { try Bool.fetchAll($0, sql: "SELECT ask_every_time FROM approval_prompt ORDER BY id") } == [false, false])
}

@Test func theMigrationsRunInTheOrderTheBranchAddedThem() {
    let names = RickDatabase.migrator().migrations
    let tail = ["chat_v2_segment_pinned", "phone_surfaces_quick_replies", "routines_v2_options", "review_fix_ask_every_time", "sync_outbox_delete_then_insert", "presence_is_a_rowid_table", "message_active_indexes", "message_search_insert_settled", "sync_blob_pending_index", "work_snapshot_indexes", "routine_files_v1", "goals_retired", "agenda_v1", "presence_hold_reason", "mac_connections"]
    #expect(Array(names.suffix(tail.count)) == tail)
}

@Test func aSecondWriteToATriggerWatchedTableQueuesOnceMoreOnAnOlderDatabase() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "review_fix_ask_every_time")
    try queue.write { db in
        for name in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'sync_goal_%'") { try db.execute(sql: "DROP TRIGGER \(name)") }
        let legacy = "INSERT OR REPLACE INTO sync_outbox (record_type, record_name, op, queued_at) VALUES ('Goal', 'goal-' || NEW.id, 'save', CURRENT_TIMESTAMP);"
        try db.execute(sql: "CREATE TRIGGER sync_goal_upd AFTER UPDATE ON goals WHEN (SELECT applying FROM sync_flag) = 0 BEGIN \(legacy) END")
    }
    try RickDatabase.migrator().migrate(queue, upTo: "sync_outbox_delete_then_insert")
    try queue.write { db in
        let upsert = "INSERT INTO goals (id, title, status, created_at, updated_at) VALUES ('g', ?, 'active', 0, 0) ON CONFLICT (id) DO UPDATE SET title = excluded.title"
        try db.execute(sql: upsert, arguments: ["one"])
        try db.execute(sql: upsert, arguments: ["two"])
    }
    #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_outbox WHERE record_name = 'goal-g'") } == 1)
    #expect(try queue.read { try String.fetchOne($0, sql: "SELECT sql FROM sqlite_master WHERE name = 'sync_goal_upd'") }?.contains("INSERT OR REPLACE") == false)
}

@Test func retiringGoalsDropsTheTableAndItsQueuedAndSyncedRecords() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "routine_files_v1")
    try queue.write { db in
        try db.execute(sql: "INSERT INTO goals (id, title, status, created_at, updated_at) VALUES ('g', 'Run a marathon', 'active', 0, 0)")
        try db.execute(sql: "INSERT INTO sync_record (record_type, record_name) VALUES ('Goal', 'goal-g'), ('Segment', 'seg-s')")
    }
    #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_outbox WHERE record_type = 'Goal'") } == 1)
    try RickDatabase.migrator().migrate(queue)
    try queue.read { db throws in
        #expect(try !db.tableExists("goals"))
        #expect(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE name LIKE 'sync_goal_%' OR name = 'goals_status'").isEmpty)
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE record_type = 'Goal'") == 0)
        #expect(try String.fetchAll(db, sql: "SELECT record_type FROM sync_record") == ["Segment"])
    }
}

@Test func theNewIndexesExistAndASettledReplyIsStillSearchable() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue)
    let indexes = Set(try queue.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'index'") })
    #expect(indexes.isSuperset(of: ["message_active_seq", "message_segment_created", "sync_blob_pending", "mac_task_engine", "approval_prompt_created"]))
    try queue.write { db in
        try db.execute(sql: "INSERT INTO session (id, created_at) VALUES ('s', 0)")
        try db.execute(sql: "INSERT INTO segment (id, session_id, started_at) VALUES ('g', 's', 0)")
        let json = #"[{"text":{"_0":"zebra crossing"}}]"#
        try db.execute(sql: "INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at) VALUES ('m', 'g', 0, 'assistant', 'streaming', ?, 0)", arguments: [json])
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts WHERE message_fts MATCH 'zebra'") == 0, "a reply is indexed when it settles")
        try db.execute(sql: "UPDATE message SET status = 'complete' WHERE id = 'm'")
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts WHERE message_fts MATCH 'zebra'") == 1)
        try db.execute(sql: "INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at) VALUES ('n', 'g', 1, 'user', 'complete', ?, 0)", arguments: [#"[{"text":{"_0":"giraffe"}}]"#])
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts WHERE message_fts MATCH 'giraffe'") == 1)
    }
}
