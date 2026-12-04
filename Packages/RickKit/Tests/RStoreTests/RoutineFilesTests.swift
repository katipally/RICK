import Foundation
import GRDB
import os
import RHome
import RTestSupport
import Testing
@testable import RStore

private let utc = TimeZone(identifier: "UTC")!
private let start = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)

private struct Bench {
    let database: RickDatabase
    let store: RoutineStore
    let home: RickHome
    let files: RoutineFiles
    let clock = OSAllocatedUnfairLock(initialState: start)

    init() throws {
        database = try .inMemory()
        store = RoutineStore(database: database)
        home = RickHome(root: TestScratch.url("rick-files-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: home.routines, withIntermediateDirectories: true)
        let clock = clock
        files = RoutineFiles(store: store, database: database, home: home, system: { utc }, now: { clock.withLock { $0 } })
    }

    func advance(_ seconds: TimeInterval) { clock.withLock { $0 = $0.addingTimeInterval(seconds) } }
    func path(_ name: String) -> URL { home.routines.appendingPathComponent(name) }
    func write(_ name: String, _ text: String) throws { try text.write(to: path(name), atomically: false, encoding: .utf8) }
    func routines() async throws -> [Routine] { try await store.list() }
    func column(_ id: String, _ name: String) async throws -> String? {
        try await database.writer.read { try String.fetchOne($0, sql: "SELECT \(name) FROM routines WHERE id = ?", arguments: [id]) }
    }
}

private func file(_ name: String, id: String? = nil, body: String = "Read my calendar.", extra: String = "") -> String {
    "---\n" + (id.map { "id: \($0)\n" } ?? "") + "name: \(name)\nschedule: daily 08:00\n\(extra)---\n\(body)\n"
}

@Test func aFileNotWrittenByRickStartsSwitchedOff() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha"))
    #expect(try await bench.files.reconcile().isEmpty)
    let rows = try await bench.routines()
    #expect(rows.count == 1 && rows[0].name == "Alpha" && !rows[0].enabled && rows[0].nextAt == nil)
    #expect(rows[0].file?.path == "routines/a.md" && rows[0].file?.summary.isBroken == false)
    #expect(rows[0].isLive)
}

@Test func aMissingFolderDeletesNothing() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha"))
    _ = await bench.files.reconcile()
    try FileManager.default.removeItem(at: bench.home.routines)
    bench.advance(60)
    let issues = await bench.files.reconcile()
    #expect(!issues.isEmpty)
    #expect(try await bench.routines().count == 1)
}

@Test func aChangedFileUpdatesItsRowAndKeepsTheSwitch() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    _ = await bench.files.reconcile()
    try await bench.store.setEnabled("r_00000001", true, now: start, system: utc)
    let before = try #require(try await bench.store.routine("r_00000001"))
    try bench.write("a.md", file("Alpha", id: "r_00000001", body: "Read my calendar and my mail."))
    _ = await bench.files.reconcile()
    let after = try #require(try await bench.store.routine("r_00000001"))
    #expect(after.enabled && after.prompt == "Read my calendar and my mail." && after.nextAt == before.nextAt)
}

@Test func aRenamedFileKeepsItsRowByIdAndByHash() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    try bench.write("b.md", file("Beta"))
    _ = await bench.files.reconcile()
    let beta = try #require(try await bench.routines().first { $0.name == "Beta" }).id
    try FileManager.default.moveItem(at: bench.path("a.md"), to: bench.path("renamed-a.md"))
    try FileManager.default.moveItem(at: bench.path("b.md"), to: bench.path("renamed-b.md"))
    _ = await bench.files.reconcile()
    let rows = try await bench.routines()
    #expect(rows.count == 2)
    #expect(rows.first { $0.id == "r_00000001" }?.file?.path == "routines/renamed-a.md")
    #expect(rows.first { $0.id == beta }?.file?.path == "routines/renamed-b.md")
}

@Test func aCopiedFileWithTheSameIdIsBrokenNotADuplicate() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    _ = await bench.files.reconcile()
    try FileManager.default.copyItem(at: bench.path("a.md"), to: bench.path("copy.md"))
    _ = await bench.files.reconcile()
    let rows = try await bench.routines()
    #expect(rows.count == 2 && rows.filter { $0.file?.summary.isBroken == true }.count == 1)
    #expect(rows.first { $0.id == "r_00000001" }?.file?.path == "routines/a.md")
}

@Test func aDeletedFileGoesOnlyAfterItStaysGone() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha"))
    _ = await bench.files.reconcile()
    try FileManager.default.removeItem(at: bench.path("a.md"))
    _ = await bench.files.reconcile()
    #expect(try await bench.routines().count == 1)
    bench.advance(3)
    _ = await bench.files.reconcile()
    #expect(try await bench.routines().isEmpty)
}

@Test func aFileThatComesBackWithinTheDebounceIsNotRemoved() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    _ = await bench.files.reconcile()
    let text = try String(contentsOf: bench.path("a.md"), encoding: .utf8)
    try FileManager.default.removeItem(at: bench.path("a.md"))
    _ = await bench.files.reconcile()
    try bench.write("a.md", text)
    bench.advance(3)
    _ = await bench.files.reconcile()
    #expect(try await bench.routines().map(\.id) == ["r_00000001"])
}

@Test func aBrokenFileStaysVisibleStopsRunningAndRecoversWhenFixed() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    _ = await bench.files.reconcile()
    try await bench.store.setEnabled("r_00000001", true, now: start, system: utc)
    try bench.write("a.md", "---\nname: Alpha\nschedule: sometimes\n---\nbody\n")
    _ = await bench.files.reconcile()
    let broken = try #require(try await bench.store.routine("r_00000001"))
    #expect(broken.file?.summary.isBroken == true && broken.nextAt == nil && broken.prompt.isEmpty && broken.enabled)
    await #expect(throws: RoutineError.self) { try await bench.store.setEnabled("r_00000001", true, now: start, system: utc) }
    try bench.write("a.md", file("Alpha", id: "r_00000001", body: "Fixed."))
    _ = await bench.files.reconcile()
    let fixed = try #require(try await bench.store.routine("r_00000001"))
    #expect(fixed.file?.summary.isBroken == false && fixed.enabled && fixed.nextAt != nil && fixed.prompt == "Fixed.")
}

@Test func aBrokenNewFileGetsARowNamedAfterItsFile() async throws {
    let bench = try Bench()
    try bench.write("weekly-review.md", "no settings at all")
    _ = await bench.files.reconcile()
    let row = try #require(try await bench.routines().first)
    #expect(row.name == "weekly-review" && !row.enabled && row.file?.summary.isBroken == true)
}

@Test func linksAndDotFilesAreNotRoutines() async throws {
    let bench = try Bench()
    try bench.write("real.md", file("Real"))
    try bench.write(".hidden.md", file("Hidden"))
    try FileManager.default.createSymbolicLink(at: bench.path("link.md"), withDestinationURL: bench.path("real.md"))
    let issues = await bench.files.reconcile()
    #expect(try await bench.routines().map(\.name) == ["Real"])
    #expect(issues.contains { $0.message.contains("link.md") })
}

@Test func aFolderOfManyFilesIsReadAndCapped() async throws {
    let bench = try Bench()
    for index in 0..<120 { try bench.write(String(format: "r%03d.md", index), file("Routine \(index)")) }
    _ = await bench.files.reconcile()
    let rows = try await bench.routines()
    #expect(rows.count == 120)
    #expect(rows.filter { $0.file?.summary.isBroken == true }.count == 120 - RoutineStore.maxRoutines)
}

@Test func theHeartbeatFileHasItsOwnRow() async throws {
    let bench = try Bench()
    try bench.write("../HEARTBEAT.md", "---\nevery: 15m\n---\nLook around.\n")
    _ = await bench.files.reconcile()
    let row = try #require(try await bench.store.routine(RoutineFiles.heartbeatID))
    #expect(row.file?.path == "HEARTBEAT.md" && row.file?.summary.kind == .heartbeat)
    #expect(try await bench.store.promptRoutineCount() == 0)
}

@Test func aRoutineWithAFileIsEditedOnlyThroughItsFile() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    _ = await bench.files.reconcile()
    let draft = RoutineDraft(name: "Other", prompt: "x", schedule: .every(seconds: 3_600))
    await #expect(throws: RoutineError.self) { _ = try await bench.store.update("r_00000001", draft, now: start, system: utc) }
    await #expect(throws: RoutineError.self) { try await bench.store.remove("r_00000001") }
    #expect(try await bench.routines().count == 1 && FileManager.default.fileExists(atPath: bench.path("a.md").path))
}

@Test func writingAPlanIsAtomicAndRefusesAStaleBase() async throws {
    let bench = try Bench()
    let plan = try await bench.files.plan(file("Gamma"), replacing: nil)
    #expect(plan.isNew && plan.id?.hasPrefix("r_") == true && plan.file.id == plan.id && plan.diff.contains("+ name: Gamma"))
    let outcome = try await bench.files.write(plan, recordingApproval: false)
    let url = try #require(await bench.files.url(of: outcome.id))
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
    let row = try #require(try await bench.store.routine(outcome.id))
    #expect(row.enabled && row.file?.hash == plan.file.hash)

    let edit = try await bench.files.plan(try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "Read my calendar.", with: "Read my mail."), replacing: outcome.id)
    #expect(!edit.isNew && edit.baseHash == plan.file.hash)
    try bench.write(url.lastPathComponent, "---\nid: \(outcome.id)\nname: Gamma\nschedule: daily 09:00\n---\nChanged by hand.\n")
    await #expect(throws: RoutineError.self) { _ = try await bench.files.write(edit, recordingApproval: false) }
    await #expect(throws: RoutineError.self) { _ = try await bench.files.plan(file("Other", id: "r_ffffffff"), replacing: outcome.id) }
}

@Test func twoNewRoutinesWithTheSameNameGetDistinctFiles() async throws {
    let bench = try Bench()
    let first = try await bench.files.write(try await bench.files.plan(file("Same"), replacing: nil), recordingApproval: false)
    let second = try await bench.files.write(try await bench.files.plan(file("Same"), replacing: nil), recordingApproval: false)
    #expect(first.path != second.path && first.id != second.id)
}

@Test func anApprovalSurvivesAnEditToThePromptAndEndsWithANewCommand() async throws {
    let bench = try Bench()
    let steps = "steps:\n  - id: build\n    run: swift build\n"
    let plan = try await bench.files.plan(file("Builder", extra: steps), replacing: nil)
    #expect(plan.needsApproval)
    let id = try await bench.files.write(plan, recordingApproval: true).id
    #expect(try await bench.files.approval(of: id)?.fileHash == plan.file.approvalHash)
    #expect(try await bench.store.routine(id)?.file?.summary.needsApproval == false)

    let url = try #require(await bench.files.url(of: id))
    let text = try String(contentsOf: url, encoding: .utf8)
    let prompt = try await bench.files.plan(text.replacingOccurrences(of: "Read my calendar.", with: "Read my mail."), replacing: id)
    #expect(!prompt.needsApproval)
    let command = try await bench.files.plan(text.replacingOccurrences(of: "swift build", with: "rm -rf build"), replacing: id)
    #expect(command.needsApproval)
}

@Test func aProposalFromThePhoneIsWrittenOrRefusedAndMarkedHandled() async throws {
    let bench = try Bench()
    try bench.write("a.md", file("Alpha", id: "r_00000001"))
    _ = await bench.files.reconcile()
    let base = try #require(try await bench.column("r_00000001", "file_hash"))
    let proposed = file("Alpha", id: "r_00000001", body: "From the phone.")
    let at = start.addingTimeInterval(10)
    try await bench.database.writer.write {
        try $0.execute(sql: "UPDATE routines SET proposed_text = ?, proposed_base = ?, proposed_at = ? WHERE id = 'r_00000001'", arguments: [proposed, base, at])
    }
    #expect(try await bench.store.routine("r_00000001")?.file?.proposalPending == true)
    await bench.files.applyProposal("r_00000001")
    let row = try #require(try await bench.store.routine("r_00000001"))
    #expect(row.prompt == "From the phone." && row.file?.proposalPending == false && row.file?.proposalError == nil)

    try await bench.database.writer.write {
        try $0.execute(sql: "UPDATE routines SET proposed_text = ?, proposed_base = ?, proposed_at = ? WHERE id = 'r_00000001'", arguments: [proposed, base, at.addingTimeInterval(10)])
    }
    await bench.files.applyProposal("r_00000001")
    let stale = try #require(try await bench.store.routine("r_00000001"))
    #expect(stale.file?.proposalPending == false && stale.file?.proposalError == "The file changed on the Mac. Ask again.")
}

@Test func aNewRoutineProposedByThePhoneGetsAFileAndIsSwitchedOn() async throws {
    let bench = try Bench()
    let row = try await bench.store.add(RoutineDraft(name: "Phone made", prompt: "Read my calendar.", schedule: .daily(hour: 8, minute: 0, weekdays: [])), now: start, system: utc)
    try await bench.store.setEnabled(row.id, false, now: start, system: utc)
    let text = file("Phone made", id: row.id)
    try await bench.database.writer.write {
        try $0.execute(sql: "UPDATE routines SET proposed_text = ?, proposed_at = ? WHERE id = ?", arguments: [text, start, row.id])
    }
    #expect(try await bench.store.routine(row.id)?.file?.proposalPending == true)
    await bench.files.applyProposal(row.id)
    let made = try #require(try await bench.store.routine(row.id))
    #expect(made.enabled && made.file?.path.hasPrefix("routines/") == true && made.prompt == "Read my calendar.")
}

@Test func migrationMovesRowsIntoFilesOnceAndKeepsWhatTheyHad() async throws {
    let bench = try Bench()
    let draft = RoutineDraft(name: "Morning", prompt: "Read my calendar", schedule: .daily(hour: 8, minute: 0, weekdays: []), zone: "UTC")
    let added = try await bench.store.add(draft, now: start, system: utc)
    let reminder = try await bench.store.add(RoutineDraft(name: "Call mom", prompt: "", schedule: .once(start.addingTimeInterval(3_600)), action: .remind), now: start, system: utc)
    let goal = try await bench.store.add(RoutineDraft(name: "Goal work", prompt: "Advance it", schedule: .every(seconds: 3_600), options: RoutineOptions(goalID: "g_1")), now: start, system: utc)
    let hashBefore = try await bench.column(added.id, "grants_hash")

    #expect(try await RoutineFileMigration.run(store: bench.store, database: bench.database, home: bench.home, system: utc, now: start) == 1)
    let moved = try #require(try await bench.store.routine(added.id))
    #expect(moved.file?.path == "routines/morning.md" && moved.enabled && moved.nextAt == added.nextAt && moved.createdAt == added.createdAt)
    #expect(try await bench.column(added.id, "grants_hash") == (hashBefore ?? PromptHash.of("Read my calendar")))
    #expect(try String(contentsOf: bench.path("morning.md"), encoding: .utf8).contains("id: \(added.id)"))
    let untouched = [try await bench.store.routine(reminder.id), try await bench.store.routine(goal.id)]
    #expect(untouched.allSatisfy { $0 != nil && $0?.file == nil })

    #expect(try await RoutineFileMigration.run(store: bench.store, database: bench.database, home: bench.home, system: utc, now: start) == 0)
    #expect(try await bench.files.reconcile().isEmpty)
    #expect(try await bench.routines().count == 3)
}

@Test func migrationAdoptsAFileWrittenJustBeforeACrash() async throws {
    let bench = try Bench()
    let added = try await bench.store.add(RoutineDraft(name: "Morning", prompt: "Read my calendar", schedule: .daily(hour: 8, minute: 0, weekdays: []), zone: "UTC"), now: start, system: utc)
    try bench.write("morning.md", file("Morning", id: added.id, body: "Read my calendar"))
    #expect(try await RoutineFileMigration.run(store: bench.store, database: bench.database, home: bench.home, system: utc, now: start) == 0)
    #expect(try await bench.routines().count == 1)
    _ = await bench.files.reconcile()
    let row = try #require(try await bench.store.routine(added.id))
    #expect(row.file?.path == "routines/morning.md" && row.enabled)
    #expect((try FileManager.default.contentsOfDirectory(atPath: bench.home.routines.path)).count == 1)
}

@Test func migrationNeverOverwritesAFileWithTheSameName() async throws {
    let bench = try Bench()
    try bench.write("morning.md", "someone else's file")
    let added = try await bench.store.add(RoutineDraft(name: "Morning", prompt: "Read my calendar", schedule: .every(seconds: 3_600)), now: start, system: utc)
    #expect(try await RoutineFileMigration.run(store: bench.store, database: bench.database, home: bench.home, system: utc, now: start) == 1)
    #expect(try String(contentsOf: bench.path("morning.md"), encoding: .utf8) == "someone else's file")
    #expect(try await bench.store.routine(added.id)?.file?.path == "routines/morning-2.md")
}

@Test func migrationLeavesManagedRowsAndAPhoneRoutineWaitingForItsFileAlone() async throws {
    let bench = try Bench()
    let habit = try await bench.store.add(RoutineDraft(name: "Open news", prompt: "Open the news", schedule: .every(seconds: 3_600), options: RoutineOptions(managed: true)), now: start, system: utc)
    let waiting = try await bench.store.add(RoutineDraft(name: "From phone", prompt: "Check mail", schedule: .every(seconds: 3_600)), now: start, system: utc)
    try await bench.database.writer.write { try $0.execute(sql: "UPDATE routines SET proposed_text = 'x', proposed_at = ? WHERE id = ?", arguments: [start, waiting.id]) }
    #expect(try await RoutineFileMigration.run(store: bench.store, database: bench.database, home: bench.home, system: utc, now: start) == 0)
    #expect(try await bench.store.routine(habit.id)?.file == nil)
    let left = try await bench.store.routine(waiting.id)?.file
    #expect(left?.path == "" && left?.proposalPending == true, "still waiting for the Mac to write its file")
    #expect(try await bench.store.routine(habit.id)?.isManaged == true)
}

@Test func aHeartbeatRickWritesStartsSwitchedOnAndOneDroppedInByHandStartsOff() async throws {
    let bench = try Bench()
    let made = try await bench.files.plan("---\nevery: 15m\n---\nLook around.\n", replacing: RoutineFiles.heartbeatID)
    _ = try await bench.files.write(made, recordingApproval: false)
    #expect(try await bench.store.routine(RoutineFiles.heartbeatID)?.enabled == true)
    let other = try Bench()
    try other.write("../HEARTBEAT.md", "---\nevery: 15m\n---\nLook around.\n")
    _ = await other.files.reconcile()
    #expect(try await other.store.routine(RoutineFiles.heartbeatID)?.enabled == false)
}

@Test func stepRunsAndHeartbeatTasksSurviveInTheirLocalTables() async throws {
    let database = try RickDatabase.inMemory()
    let store = RoutineStore(database: database)
    let routine = try await store.add(RoutineDraft(name: "Morning", prompt: "p", schedule: .every(seconds: 3_600)), now: start, system: utc)
    let run = try await database.writer.write { db -> Int64 in
        try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES (?, ?, ?, 'ran', '')", arguments: [routine.id, start, start])
        return db.lastInsertedRowID
    }
    let steps = StepRunStore(database: database)
    var outputs = StepOutputs(slot: start)
    try await steps.begin(run: run, routine: routine.id, task: "t_1", fileHash: "h", outputs: outputs, now: start)
    outputs.steps["a"] = StepOutput(text: "done")
    try await steps.save(run: run, cursor: 1, outputs: outputs, now: start)
    try await steps.park(run: run, step: "ask", token: "tok", expiresAt: start.addingTimeInterval(900))
    let waiting = try await steps.awaiting()
    #expect(waiting.count == 1 && waiting[0].cursor == 1 && waiting[0].token == "tok" && waiting[0].outputs.steps["a"]?.text == "done")
    try await steps.finish(run: run, .done)
    #expect(try await steps.awaiting().isEmpty)
    #expect(try await steps.record(run: run)?.state == .done)

    let heartbeat = HeartbeatStore(database: database)
    #expect(try await heartbeat.lastRun(of: "inbox") == nil)
    try await heartbeat.markRun(["inbox", "mail"], at: start)
    try await heartbeat.markRun(["inbox"], at: start.addingTimeInterval(60))
    #expect(try await heartbeat.lastRun(of: "inbox") == start.addingTimeInterval(60))
    #expect(try await heartbeat.lastRun(of: "mail") == start)
}

@Test func theMigrationAddsItsColumnsAndTablesToAnExistingDatabase() async throws {
    let database = try RickDatabase.inMemory()
    let (columns, tables) = try await database.writer.read { db in
        (try db.columns(in: "routines").map(\.name), try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
    }
    for name in ["file_path", "file_hash", "file_text", "file_summary", "proposed_text", "proposed_base", "proposed_at", "proposed_handled_at", "proposal_error"] { #expect(columns.contains(name), "\(name)") }
    for name in ["routine_approvals", "routine_step_runs", "heartbeat_tasks"] { #expect(tables.contains(name), "\(name)") }
}
