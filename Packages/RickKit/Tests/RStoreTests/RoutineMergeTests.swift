import Foundation
import GRDB
import RChat
import RHome
import Testing
@testable import RStore
import RTestSupport

private let now = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)
private let utc = TimeZone(identifier: "UTC")!

private struct OldSpec: Codable { var kind = "time"; var text: String?; var until: Date? }

private let legacyReminders = """
    CREATE TABLE reminders (id TEXT PRIMARY KEY, title TEXT NOT NULL, due_at DATETIME NOT NULL, recurrence_json TEXT, why TEXT NOT NULL, chat_id TEXT, meeting_id TEXT, task_id TEXT,
        status TEXT NOT NULL, notified_at DATETIME, created_at DATETIME NOT NULL, completed_at DATETIME)
    """

/// A database file as it was before routines took reminders and follow-ups in: migrated up to the last step before the merge, with the reminders table the earlier steps made, and `seed` run on it.
private func legacyFolder(reminders: String = legacyReminders, _ seed: (Database) throws -> Void = { _ in }) throws -> URL {
    let folder = TestScratch.url("rick-merge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let queue = try DatabaseQueue(path: folder.appendingPathComponent(RickHome.databaseName).path)
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue, upTo: "crew_task_role")
    try queue.write { db in
        try db.execute(sql: reminders)
        try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v21_reminders'), ('reminders_drop_frame_id')")
        try seed(db)
    }
    return folder
}

/// Opens the folder the way the app does, which runs the merge.
private func migrated(_ seed: (Database) throws -> Void = { _ in }) async throws -> RickDatabase {
    try await RickDatabase.open(directory: try legacyFolder(seed))
}

private func reminder(_ db: Database, _ id: String, _ title: String = "t", due: Date = now.addingTimeInterval(3600), recurrence: RoutineSchedule? = nil, status: String = "open", notified: Date? = nil, completed: Date? = nil, why: String = "", chat: String? = nil, meeting: String? = nil, task: String? = nil) throws {
    let json = try recurrence.map { String(decoding: try RoutineStore.encoder.encode($0), as: UTF8.self) }
    try db.execute(sql: "INSERT INTO reminders (id, title, due_at, recurrence_json, why, chat_id, meeting_id, task_id, status, notified_at, created_at, completed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                   arguments: [id, title, due, json, why, chat, meeting, task, status, notified, now.addingTimeInterval(-86_400), completed])
}

private func task(_ db: Database, _ id: String, conversation: String?) throws {
    try db.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at, conversation) VALUES (?, 'chat', 'g', 'waiting', '', '', 0, 0, 0, ?, ?, ?)", arguments: [id, now, now, conversation])
}

private func wait(_ db: Database, _ id: String, task: String, kind: String = "time", state: String = "pending", text: String? = "Ask how it went", until: Date? = now.addingTimeInterval(7200), summary: String? = nil) throws {
    let spec = kind == "time" ? String(decoding: try JSONEncoder().encode(OldSpec(text: text, until: until)), as: UTF8.self) : "{}"
    try db.execute(sql: "INSERT INTO waits (id, task_id, kind, spec, summary, created_at, deadline_at, next_check_at, check_every, failures, state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 5, 0, ?)",
                   arguments: [id, task, kind, spec, summary ?? (kind == "time" ? "your follow-up: " + (text ?? "") : "a file to exist"), now.addingTimeInterval(-60), until ?? now, now, state])
}

private func routines(_ database: RickDatabase) async throws -> [String: Routine] {
    let store = RoutineStore(database: database)
    var found: [String: Routine] = [:]
    for scope in [RoutineStore.Scope.due, .upcoming, .finished] { for routine in try await store.page(scope, now: now, limit: 5_000) { found[routine.id] = routine } }
    return found
}

@Test func anEmptyDatabaseMigratesToRoutinesThatHaveTheNewColumnsAndNoReminderTable() async throws {
    let database = try await migrated()
    try await database.reader.read { (db: Database) throws in
        #expect(try !db.tableExists("reminders"))
        let columns = Set(try db.columns(in: "routines").map(\.name))
        #expect(["action", "status", "timer", "notified_at", "completed_at", "chat_id", "meeting_id", "task_id"].allSatisfy(columns.contains))
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines") == 0)
    }
}

@Test func aFreshDatabaseNeverMakesTheReminderTable() async throws {
    let database = try RickDatabase.inMemory()
    let tables = try await database.reader.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
    #expect(!tables.contains("reminders") && tables.contains("routines"))
}

@Test func everyKindOfReminderBecomesTheRoutineItWas() async throws {
    let daily = RoutineSchedule.daily(hour: 9, minute: 30, weekdays: [])
    let database = try await migrated { db in
        try reminder(db, "rm_open", "Call the vet", why: "You said Friday", chat: "c1", meeting: "m1", task: "t1")
        try reminder(db, "rm_fired", "Pay rent", due: now.addingTimeInterval(-300), notified: now.addingTimeInterval(-290))
        try reminder(db, "rm_daily", "Water", due: now.addingTimeInterval(-300), recurrence: daily, notified: now.addingTimeInterval(-290))
        try reminder(db, "rm_daily_wait", "Stretch", due: now.addingTimeInterval(1800), recurrence: .every(seconds: 3600))
        try reminder(db, "rm_snoozed", "Later", due: now.addingTimeInterval(900), status: "snoozed")
        try reminder(db, "rm_done", "Done thing", due: now.addingTimeInterval(-9_000), status: "done", notified: now.addingTimeInterval(-8_000), completed: now.addingTimeInterval(-7_000))
        try reminder(db, "rm_dismissed", "Nope", due: now.addingTimeInterval(-9_000), status: "dismissed", completed: now.addingTimeInterval(-6_000))
        try reminder(db, "rm_timer", "Timer: Eggs", due: now.addingTimeInterval(300))
        try reminder(db, "rm_bare", "Timer: ", due: now.addingTimeInterval(300))
    }
    let found = try await routines(database)
    #expect(found.count == 9)

    let open = try #require(found["rm_open"])
    #expect(open.action == .remind && open.status == .open && open.name == "Call the vet" && open.prompt == "You said Friday" && open.chatID == "c1" && open.meetingID == "m1" && open.taskID == "t1")
    #expect(open.schedule == .once(now.addingTimeInterval(3600)) && open.nextAt == now.addingTimeInterval(3600) && open.enabled && !open.isFollowUp && !open.timer)

    let fired = try #require(found["rm_fired"])
    #expect(fired.status == .open && fired.nextAt == nil && fired.notifiedAt == now.addingTimeInterval(-290) && fired.isDue(at: now), "a once reminder already shown still waits for the person")

    let surfaced = try #require(found["rm_daily"])
    #expect(surfaced.schedule == daily && surfaced.notifiedAt != nil && surfaced.repeats && surfaced.isLive)
    #expect(try #require(surfaced.nextAt) > Date().addingTimeInterval(-1), "a repeating reminder shown and unanswered gets its next time, not the one it already had")

    let coming = try #require(found["rm_daily_wait"])
    #expect(coming.schedule == .every(seconds: 3600) && coming.nextAt == now.addingTimeInterval(1800) && coming.notifiedAt == nil)

    let snoozed = try #require(found["rm_snoozed"])
    #expect(snoozed.status == .snoozed && snoozed.nextAt == now.addingTimeInterval(900) && snoozed.notifiedAt == nil)

    let done = try #require(found["rm_done"]), dismissed = try #require(found["rm_dismissed"])
    #expect(done.status == .done && done.completedAt == now.addingTimeInterval(-7_000) && done.nextAt == nil && !done.isLive)
    #expect(dismissed.status == .dismissed && dismissed.completedAt == now.addingTimeInterval(-6_000) && dismissed.nextAt == nil)

    let timer = try #require(found["rm_timer"])
    #expect(timer.timer && timer.name == "Eggs", "the title prefix that marked a timer becomes a flag")
    #expect(found["rm_bare"]?.timer == false && found["rm_bare"]?.name == "Timer: ", "a title that is only the prefix is left as it is")
}

@Test func pendingTimeWaitsBecomeFollowUpsAndOtherWaitsStay() async throws {
    let database = try await migrated { db in
        try task(db, "t1", conversation: "chat-7")
        try task(db, "t2", conversation: nil)
        try wait(db, "w_pending", task: "t1")
        try wait(db, "w_noconversation", task: "t2", text: "Nudge Sam", until: now.addingTimeInterval(60))
        try wait(db, "w_gone", task: "t_missing", text: "Orphan")
        try wait(db, "w_met", task: "t1", state: "met")
        try wait(db, "w_cancelled", task: "t1", state: "cancelled")
        try wait(db, "w_file", task: "t1", kind: "fileExists")
    }
    let found = try await routines(database)
    #expect(Set(found.keys) == ["w_pending", "w_noconversation", "w_gone"], "ended time waits were history nobody listed")
    let pending = try #require(found["w_pending"])
    #expect(pending.isFollowUp && pending.action == .prompt && pending.taskID == "t1" && pending.chatID == "chat-7" && pending.name == "Ask how it went" && pending.prompt == "Ask how it went")
    #expect(pending.schedule == .once(now.addingTimeInterval(7200)) && pending.nextAt == now.addingTimeInterval(7200) && pending.status == .open)
    #expect(found["w_noconversation"]?.chatID == nil && found["w_noconversation"]?.taskID == "t2")
    try await database.reader.read { (db: Database) throws in
        #expect(try String.fetchAll(db, sql: "SELECT id FROM waits ORDER BY id") == ["w_file"], "only the condition wait is left in waits")
    }
    #expect(try await WaitStore(database: database).parked(on: "t1") == ["a file to exist", "your follow-up: Ask how it went"])
}

@Test func routinesThatAlreadyExistedKeepWorkingAndAFinishedOnceRoutineIsDone() async throws {
    let once = String(decoding: try RoutineStore.encoder.encode(RoutineSchedule.once(now.addingTimeInterval(-3600))), as: UTF8.self)
    let future = String(decoding: try RoutineStore.encoder.encode(RoutineSchedule.once(now.addingTimeInterval(3600))), as: UTF8.self)
    let every = String(decoding: try RoutineStore.encoder.encode(RoutineSchedule.every(seconds: 3600)), as: UTF8.self)
    let database = try await migrated { db in
        for (id, schedule, enabled, next) in [("r_ran", once, 1, nil), ("r_off", future, 0, nil), ("r_pending", future, 1, now.addingTimeInterval(3600)), ("r_every", every, 1, now.addingTimeInterval(60))] as [(String, String, Int, Date?)] {
            try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, next_at, created_at, updated_at) VALUES (?, ?, 'p', ?, 'run', ?, ?, ?, ?)", arguments: [id, id, schedule, enabled, next, now, now])
        }
        try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES ('r_ran', ?, ?, 'ran', '')", arguments: [now.addingTimeInterval(-3600), now.addingTimeInterval(-3590)])
    }
    let found = try await routines(database)
    #expect(found["r_ran"]?.status == .done && found["r_ran"]?.completedAt == now.addingTimeInterval(-3590) && found["r_ran"]?.action == .prompt)
    #expect(found["r_off"]?.status == .open && found["r_off"]?.enabled == false, "a switched-off once routine is paused, not finished")
    #expect(found["r_pending"]?.status == .open && found["r_every"]?.status == .open && found["r_every"]?.nextAt == now.addingTimeInterval(60))
}

@Test func thousandsOfRemindersMoveInBatchesAndKeepTheirIds() async throws {
    let total = RoutineMerge.batch * 2 + 123
    let database = try await migrated { db in
        for index in 0..<total { try reminder(db, "rm_\(index)", "r\(index)", due: now.addingTimeInterval(Double(index + 60))) }
    }
    try await database.reader.read { (db: Database) throws in
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines WHERE action = 'remind'") == total)
        #expect(try String.fetchOne(db, sql: "SELECT id FROM routines WHERE name = 'r1000'") == "rm_1000")
        #expect(try !db.tableExists("reminders"))
    }
}

@Test func runningTheMergeAgainOrOverLeftoversChangesNothing() async throws {
    let database = try await migrated { db in try reminder(db, "rm_one", "once") }
    try await database.writer.write { db in
        try RoutineMerge.run(in: db)
        try db.execute(sql: legacyReminders)
        try reminder(db, "rm_one", "changed after the copy")
        try RoutineMerge.run(in: db)
    }
    try await database.reader.read { (db: Database) throws in
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines") == 1)
        #expect(try String.fetchOne(db, sql: "SELECT name FROM routines WHERE id = 'rm_one'") == "once", "a row already moved is not overwritten")
        #expect(try !db.tableExists("reminders"))
    }
}

@Test func aMigrationThatFailsHalfwayLeavesTheOldTablesAndNothingNew() async throws {
    // The trigger makes the copy fail after the new columns were added.
    let folder = try legacyFolder { db in
        try db.execute(sql: "INSERT INTO reminders (id, title, due_at, why, status, created_at) VALUES ('rm_x', 't', ?, '', 'open', ?)", arguments: [now, now])
        try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON routines BEGIN SELECT RAISE(ABORT, 'refused'); END")
    }
    await #expect(throws: (any Error).self) { _ = try await RickDatabase.open(directory: folder) }
    let queue = try DatabaseQueue(path: folder.appendingPathComponent(RickHome.databaseName).path)
    try await queue.read { (db: Database) throws in
        #expect(try db.tableExists("reminders"))
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM reminders") == 1)
        #expect(!(try db.columns(in: "routines").map(\.name)).contains("action"), "the new columns were rolled back with the copy")
    }
}

@Test func aHundredThousandRemindersMigrateInSecondsAndLeaveTheDueIndexesReadyForTheTick() async throws {
    let total = 100_000
    let folder = try legacyFolder { db in
        for index in 0..<total { try reminder(db, "rm_\(index)", "r\(index)", due: now.addingTimeInterval(Double(index + 60)), status: index % 5 == 0 ? "done" : "open", completed: index % 5 == 0 ? now : nil) }
    }
    let clock = ContinuousClock()
    var database: RickDatabase?
    let elapsed = try await clock.measure { database = try await RickDatabase.open(directory: folder) }
    let opened = try #require(database)
    print("MERGE 100k", elapsed)
    #expect(elapsed < .seconds(30), "\(elapsed)")
    try await opened.reader.read { (db: Database) throws in
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines") == total)
        #expect(try !db.tableExists("reminders"))
    }
    let store = RoutineStore(database: opened)
    let due = try await clock.measure { _ = try await store.dueReminders(now: now.addingTimeInterval(1_000), limit: 50); _ = try await store.nextDue(); try await store.rezone(now: now, system: utc) }
    #expect(due < .milliseconds(250), "\(due)")
}

@Test func aReminderWithAnUnreadableDateIsSkippedAndTheMergeStillFinishes() async throws {
    let database = try await migrated { db in
        try reminder(db, "rm_good", "Call")
        try reminder(db, "rm_bad", "Broken")
        try db.execute(sql: "UPDATE reminders SET due_at = 'garbage' WHERE id = 'rm_bad'")
    }
    #expect(try await routines(database).keys.sorted() == ["rm_good"])
}