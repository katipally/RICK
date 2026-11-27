import Foundation
import GRDB
import os
import RChat
import RHome
import Testing
@testable import RStore

private let utc = TimeZone(identifier: "UTC")!
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
private let newYork = TimeZone(identifier: "America/New_York")!
private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)

private func draft(_ name: String = "Morning", schedule: RoutineSchedule = .daily(hour: 8, minute: 0, weekdays: []), zone: String? = "UTC", missed: MissedPolicy = .run, check: RoutineCheck? = nil) -> RoutineDraft {
    RoutineDraft(name: name, prompt: "Read my calendar", schedule: schedule, zone: zone, missed: missed, check: check)
}

@Test func noRoutinesIsAnEmptyListAndUnknownIdsAreErrorsNotCrashes() async throws {
    let store = RoutineStore(database: try .inMemory())
    #expect(try await store.list().isEmpty)
    #expect(try await store.due(now: noon).isEmpty)
    #expect(try await store.routine("r_missing") == nil)
    #expect(try await store.runs(of: "r_missing").isEmpty)
    await #expect(throws: RoutineError.self) { try await store.remove("r_missing") }
    await #expect(throws: RoutineError.self) { try await store.setEnabled("r_missing", true) }
    await #expect(throws: RoutineError.self) { try await store.runNow("r_missing") }
}

@Test func addingValidatesEverythingTheUserTypes() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(draft(), now: noon, system: utc)
    #expect(routine.id.hasPrefix("r_") && routine.enabled && routine.lastRun == nil)
    #expect(routine.nextAt == (try Date("2026-11-03T08:00:00Z", strategy: .iso8601)))
    for bad in [draft(""), draft("  \n "), draft("two\nlines"), draft(String(repeating: "n", count: 81)),
                draft(zone: "Mars/Olympus"), draft(schedule: .every(seconds: 5)), draft(schedule: .once(noon)), draft(schedule: .once(noon.addingTimeInterval(-1))),
                draft(check: .fileChanged(path: "relative/file")), RoutineDraft(name: "x", prompt: "  ", schedule: .every(seconds: 60)),
                RoutineDraft(name: "x", prompt: String(repeating: "p", count: 6001), schedule: .every(seconds: 60))] {
        await #expect(throws: RoutineError.self) { _ = try await store.add(bad, now: noon, system: utc) }
    }
    #expect(try await store.list().count == 1)
    let long = try await store.add(draft(String(repeating: "ä", count: 80)), now: noon, system: utc)
    #expect(long.name.count == 80)
}

@Test func theRoutineCapIsEnforced() async throws {
    let store = RoutineStore(database: try .inMemory())
    for number in 0..<RoutineStore.maxRoutines { _ = try await store.add(draft("R\(number)", schedule: .every(seconds: 3600)), now: noon, system: utc) }
    await #expect(throws: RoutineError.self) { _ = try await store.add(draft("one more"), now: noon, system: utc) }
    #expect(try await store.list().count == RoutineStore.maxRoutines)
}

@Test func aRoutineHeldForTheNetworkStaysHeldAcrossARelaunchUntilItsSlotIsClaimed() async throws {
    let database = try RickDatabase.inMemory()
    let before = RoutineStore(database: database)
    let routine = try await before.add(draft(missed: .skip), now: noon, system: utc)
    #expect(try await before.isHeldOffline(routine.id) == false)
    try await before.holdOffline(routine.id)
    let after = RoutineStore(database: database)
    #expect(try await after.isHeldOffline(routine.id), "a relaunch while offline still knows it waited for the network")
    let slot = routine.nextAt!
    _ = try await after.settle(routine.id, slot: slot, next: slot.addingTimeInterval(86400), kind: .ran, note: "", now: slot.addingTimeInterval(3600))
    #expect(try await after.isHeldOffline(routine.id) == false, "the run it waited for clears the mark")
    #expect(try await after.isHeldOffline("r_missing") == false)
}

@Test func aSlotCanBeClaimedOnceNoMatterHowManyTimesItIsTried() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(draft(), now: noon, system: utc)
    let slot = routine.nextAt!, next = slot.addingTimeInterval(86400)
    let first = try await store.settle(routine.id, slot: slot, next: next, kind: .ran, note: "", now: slot)
    let again = try await store.settle(routine.id, slot: slot, next: next, kind: .ran, note: "", now: slot)
    #expect(first != nil && again == nil)
    #expect(try await store.runs(of: routine.id).count == 1)
    #expect(try await store.routine(routine.id)?.nextAt == next)
}

@Test func dueFindsOnlyEnabledRoutinesWhoseTimeHasCome() async throws {
    let store = RoutineStore(database: try .inMemory())
    let early = try await store.add(draft("early", schedule: .every(seconds: 60)), now: noon, system: utc)
    _ = try await store.add(draft("late", schedule: .every(seconds: 3600)), now: noon, system: utc)
    let off = try await store.add(draft("off", schedule: .every(seconds: 60)), now: noon, system: utc)
    try await store.setEnabled(off.id, false, now: noon, system: utc)
    #expect(try await store.due(now: noon.addingTimeInterval(59)).isEmpty)
    #expect(try await store.due(now: noon.addingTimeInterval(61)).map(\.id) == [early.id])
    #expect(try await store.routine(off.id)?.nextAt == nil)
    try await store.setEnabled(off.id, true, now: noon.addingTimeInterval(100), system: utc)
    #expect(try await store.routine(off.id)?.nextAt == noon.addingTimeInterval(160), "switching on counts from now and does not make up the time it was off")
}

@Test func updateReplacesTheFieldsAndMovesTheNextTimeOnlyWhenTheScheduleOrSwitchChanged() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(draft("digest", schedule: .every(seconds: 3600)), now: noon, system: utc)
    let renamed = try await store.update(routine.id, draft("morning digest", schedule: .every(seconds: 3600)), now: noon.addingTimeInterval(600), system: utc)
    #expect(renamed.name == "morning digest" && renamed.nextAt == routine.nextAt, "a rename keeps the time it was due")
    let moved = try await store.update(routine.id, draft("morning digest", schedule: .every(seconds: 7200)), now: noon.addingTimeInterval(600), system: utc)
    #expect(moved.nextAt == noon.addingTimeInterval(7800) && moved.schedule == .every(seconds: 7200))
    let off = try await store.update(routine.id, draft("morning digest", schedule: .every(seconds: 7200)), enabled: false, now: noon, system: utc)
    #expect(!off.enabled && off.nextAt == nil)
    let on = try await store.update(routine.id, draft("morning digest", schedule: .every(seconds: 7200)), enabled: true, now: noon.addingTimeInterval(100), system: utc)
    #expect(on.enabled && on.nextAt == noon.addingTimeInterval(7300))
    let watched = try await store.update(routine.id, draft("watch", check: .taskFinished), now: noon, system: utc)
    #expect(watched.check == .taskFinished && watched.missed == .run)
    await #expect(throws: RoutineError.self) { try await store.update(routine.id, draft(""), now: noon, system: utc) }
    await #expect(throws: RoutineError.self) { try await store.update("r_missing", draft(), now: noon, system: utc) }
    #expect(try await store.routine(routine.id)?.name == "watch", "a refused edit changes nothing")
}

@Test func runNowMakesAnEnabledRoutineDueAndOnlyThat() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(draft(), now: noon, system: utc)
    try await store.runNow(routine.id, now: noon)
    #expect(try await store.due(now: noon).map(\.id) == [routine.id])
    try await store.setEnabled(routine.id, false, now: noon, system: utc)
    await #expect(throws: RoutineError.self) { try await store.runNow(routine.id, now: noon) }
}

@Test func onlyTheNewestRunsAreKept() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(draft(schedule: .every(seconds: 60)), now: noon, system: utc)
    for number in 0..<(RoutineStore.keptRunLimit + 25) {
        let slot = noon.addingTimeInterval(Double(number + 1) * 60)
        _ = try await store.settle(routine.id, slot: slot, next: slot.addingTimeInterval(60), kind: .skipped, note: "n\(number)", now: slot)
    }
    let runs = try await store.runs(of: routine.id, limit: 1000)
    #expect(runs.count == RoutineStore.keptRunLimit)
    #expect(runs.first?.note == "n\(RoutineStore.keptRunLimit + 24)" && runs.last?.note == "n25")
}

@Test func aBackwardsClockPullsALaterTimeBackAndAClaimedSlotStaysClaimed() async throws {
    let store = RoutineStore(database: try .inMemory())
    let interval = try await store.add(draft("every", schedule: .every(seconds: 3600)), now: noon, system: utc)
    let daily = try await store.add(draft("daily"), now: noon, system: utc)
    // The clock was set back two days: the interval routine's stored time is now far beyond one interval away.
    let back = noon.addingTimeInterval(-2 * 86400)
    try await store.reanchor(now: back, system: utc)
    #expect(try await store.routine(interval.id)?.nextAt == back.addingTimeInterval(3600))
    #expect(try await store.routine(daily.id)?.nextAt == (try Date("2026-11-01T08:00:00Z", strategy: .iso8601)), "a wall-clock time comes back to the next real 8:00")
    // A slot that already ran is claimed, so reaching it a second time starts nothing.
    let slot = try await store.routine(daily.id)!.nextAt!
    #expect(try await store.settle(daily.id, slot: slot, next: slot.addingTimeInterval(86400), kind: .ran, note: "", now: slot) != nil)
    #expect(try await store.settle(daily.id, slot: slot, next: slot.addingTimeInterval(86400), kind: .ran, note: "", now: slot) == nil)
}

@Test func followingTheMacsZoneRecomputesWhileAPinnedZoneDoesNot() async throws {
    let store = RoutineStore(database: try .inMemory())
    let follows = try await store.add(draft("follows", zone: nil), now: noon, system: newYork)
    let pinned = try await store.add(draft("pinned", zone: "UTC"), now: noon, system: newYork)
    #expect(try await store.routine(follows.id)?.nextAt == (try Date("2026-11-02T08:00:00-05:00", strategy: .iso8601)))
    try await store.rezone(now: noon, system: tokyo)
    #expect(try await store.routine(follows.id)?.nextAt == (try Date("2026-11-03T08:00:00+09:00", strategy: .iso8601)))
    #expect(try await store.routine(pinned.id)?.nextAt == pinned.nextAt)
    try await store.rezone(now: noon.addingTimeInterval(5), system: tokyo)
    #expect(try await store.routine(follows.id)?.nextAt == (try Date("2026-11-03T08:00:00+09:00", strategy: .iso8601)), "an unchanged zone changes nothing")
}

@Test func aRunIsOverlappingOnlyWhileItsTaskIsStillGoing() async throws {
    let database = try RickDatabase.inMemory()
    let store = RoutineStore(database: database), tasks = TaskStore(database: database)
    let routine = try await store.add(draft(schedule: .every(seconds: 60)), now: noon, system: utc)
    #expect(try await store.isRunning(routine.id) == false)
    let task = try await tasks.create(TaskRecord(origin: Routine.origin, goal: "g"), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    let run = try await store.settle(routine.id, slot: routine.nextAt!, next: noon.addingTimeInterval(120), kind: .ran, note: "", now: noon)!
    try await store.attach(run, task: task.id)
    #expect(try await store.isRunning(routine.id))
    #expect(try await store.runningCount() == 1)
    _ = try await tasks.update(task.id) { $0.status = .waiting; return [] }
    #expect(try await store.isRunning(routine.id), "a task waiting on something is still the previous run")
    _ = try await tasks.update(task.id) { $0.status = .completed; $0.outcome = .completed; return [] }
    #expect(try await store.isRunning(routine.id) == false)
    #expect(try await store.runningCount() == 0)
    let last = try await store.routine(routine.id)?.lastRun
    #expect(last?.taskStatus == .completed && last?.taskID == task.id)
}

@Test func aRunThatNeverGotATaskIsMarkedSkippedAtLaunchAndNotRetried() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(draft(), now: noon, system: utc)
    _ = try await store.settle(routine.id, slot: routine.nextAt!, next: noon.addingTimeInterval(120), kind: .ran, note: "", now: noon)
    try await store.reconcile()
    let run = try await store.runs(of: routine.id).first
    #expect(run?.kind == .skipped && run?.note.contains("quit") == true)
}

@Test func aFileCheckSeesAChangeAndAMissingFileIsAStateToo() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-check-\(UUID().uuidString).txt")
    defer { try? FileManager.default.removeItem(at: file) }
    let check = RoutineCheck.fileChanged(path: file.path)
    #expect(check.fingerprint() == "missing")
    try Data("one".utf8).write(to: file)
    let first = check.fingerprint()
    #expect(first != "missing" && check.fingerprint() == first)
    try Data("three".utf8).write(to: file)
    #expect(check.fingerprint() != first)
}

@Test func theNewTablesAreAdditiveAndAnOldDatabaseOpensWithThem() throws {
    let database = try RickDatabase.inMemory()
    let tables = try database.reader.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
    #expect(Set(["routines", "routine_runs", "waits", "tasks", "task_events", "audit"]).isSubset(of: Set(tables)))
}

@Test func aCalendarLookAheadTakesOneHourToTwoWeeksAndSourceChecksStartWithoutAFingerprint() async throws {
    let store = RoutineStore(database: try .inMemory())
    for bad in [0, -1, RoutineCheck.maxLookAhead + 1] {
        await #expect(throws: RoutineError.self) { _ = try await store.add(draft(check: .calendarChanged(hours: bad)), now: noon, system: utc) }
    }
    let agenda = try await store.add(draft(check: .calendarChanged(hours: RoutineCheck.maxLookAhead)), now: noon, system: utc)
    let tasks = try await store.add(draft(check: .taskFinished), now: noon, system: utc)
    #expect(try await store.routine(agenda.id)?.check == .calendarChanged(hours: 336) && tasks.check == .taskFinished)
    let states = [try await store.checkState(agenda.id), try await store.checkState(tasks.id)]
    #expect(states.allSatisfy { $0 == nil }, "a source is read at the first tick, which becomes the baseline")
}

@Test func aNameOrReasonOfCombiningMarksCannotSmuggleMegabytesPastTheCharacterLimits() async throws {
    let store = RoutineStore(database: try .inMemory())
    let bomb = "e" + String(repeating: "\u{0301}", count: 100_000)
    await #expect(throws: RoutineError.self) { _ = try await store.add(draft(bomb), now: noon, system: utc) }
    await #expect(throws: RoutineError.self) { _ = try await store.add(RoutineDraft(name: "x", prompt: bomb, schedule: .every(seconds: 60)), now: noon, system: utc) }
    let reminder = try await store.add(RoutineDraft(name: "Call", prompt: String(repeating: bomb, count: 10), schedule: .once(noon.addingTimeInterval(60)), zone: "UTC", action: .remind), now: noon, system: utc)
    #expect(reminder.prompt.utf8.count <= RoutineStore.maxWhy * String.bytesPerCharacter, "a reminder's reason is clipped by bytes too")
}

@Test func aRezoneLeavesAnIntervalOnItsGridBecauseItHasNoClockTimeToMove() async throws {
    let store = RoutineStore(database: try .inMemory())
    let every = try await store.add(draft("every", schedule: .every(seconds: 3600), zone: nil), now: noon, system: newYork)
    let daily = try await store.add(draft("daily", zone: nil), now: noon, system: newYork)
    try await store.rezone(now: noon.addingTimeInterval(1_000), system: tokyo)
    #expect(try await store.routine(every.id)?.nextAt == every.nextAt)
    #expect(try await store.routine(daily.id)?.nextAt != daily.nextAt, "a wall-clock routine still follows the zone")
}

@Test func attachingToARunThatIsGoneSaysSoInsteadOfDoingNothing() async throws {
    let store = RoutineStore(database: try .inMemory())
    await #expect(throws: RoutineError.self) { try await store.attach(404, task: "t1") }
}

@Test func theLongestPromptIsTheSharedGoalLimit() async throws {
    let store = RoutineStore(database: try .inMemory())
    let longest = String(repeating: "p", count: RickLimits.Goal.maxCharacters)
    _ = try await store.add(RoutineDraft(name: "x", prompt: longest, schedule: .every(seconds: 60)), now: noon, system: utc)
    await #expect(throws: RoutineError.self) { _ = try await store.add(RoutineDraft(name: "y", prompt: longest + "p", schedule: .every(seconds: 60)), now: noon, system: utc) }
}

private final class StoppingDelegate: TaskDelegating, @unchecked Sendable {
    private let stopped = OSAllocatedUnfairLock(initialState: [TaskID]())
    private let started = OSAllocatedUnfairLock(initialState: [String]())
    var stoppedTasks: [TaskID] { stopped.withLock { $0 } }
    var startedRoutines: [String] { started.withLock { $0 } }
    var running: Set<TaskID> { [] }
    func start(routine: String, brief: String, from: TaskID?) async throws -> BackgroundSummary { started.withLock { $0.append(routine) }; return BackgroundSummary(id: "t_new", title: "t", status: .running) }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t_new", title: "t", status: .running) }
    func start(brief: String, userWords: String, history: [NeutralMessage], agent: TaskAgent, directory: String?, from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t_new", title: "t", status: .running) }
    func start(brief: String, userWords: String, history: [NeutralMessage], agentName: String?, longJob: Bool, minutes: Int?, from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t_new", title: "t", status: .running) }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws { stopped.withLock { $0.append(id) } }
}

@Test func removingARoutineStopsTheTaskItStillHasGoingBecauseItsRecordGoesWithIt() async throws {
    let database = try RickDatabase.inMemory()
    let store = RoutineStore(database: database), tasks = TaskStore(database: database), delegate = StoppingDelegate()
    let routine = try await store.add(draft(schedule: .every(seconds: 60)), now: noon, system: utc)
    let running = try await tasks.create(TaskRecord(origin: Routine.origin, goal: "g"), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    let ended = try await tasks.create(TaskRecord(origin: Routine.origin, goal: "g"), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    _ = try await tasks.update(ended.id) { $0.status = .completed; $0.outcome = .completed; return [] }
    let first = try await store.settle(routine.id, slot: routine.nextAt!, next: noon.addingTimeInterval(120), kind: .ran, note: "", now: noon)!
    try await store.attach(first, task: ended.id)
    let second = try await store.settle(routine.id, slot: noon.addingTimeInterval(120), next: noon.addingTimeInterval(180), kind: .ran, note: "", now: noon.addingTimeInterval(120))!
    try await store.attach(second, task: running.id)
    try await store.remove(routine.id, stopping: delegate)
    #expect(delegate.stoppedTasks == [running.id], "only the run still going is stopped")
    #expect(try await store.routine(routine.id) == nil)
}

@Test func aFollowUpWhoseWakeUpWasLostWhenRickQuitIsOpenedAgainToFireAtOnce() async throws {
    let database = try RickDatabase.inMemory()
    let store = RoutineStore(database: database), tasks = TaskStore(database: database)
    let parked = try await tasks.create(TaskRecord(origin: TaskRecord.chatOrigin, goal: "g"), events: [.taskCreated(goal: "g", origin: TaskRecord.chatOrigin)])
    _ = try await tasks.update(parked.id) { $0.status = .waiting; return [] }
    let followUp = try await store.add(RoutineDraft(name: "check the build", prompt: "check the build", schedule: .once(noon.addingTimeInterval(60)), taskID: parked.id), now: noon, system: utc)
    let run = try await store.settle(followUp.id, slot: followUp.nextAt!, next: nil, kind: .ran, note: "", now: noon.addingTimeInterval(61))!
    try await store.attach(run, task: parked.id)
    #expect(try await store.routine(followUp.id)?.status == .done, "claimed, and then Rick quit before the task was continued")
    try await store.reconcile(now: noon.addingTimeInterval(500))
    let again = try #require(try await store.routine(followUp.id))
    #expect(again.status == .open && again.nextAt == noon.addingTimeInterval(500))
    // One whose task went on to wait for something else is not stranded.
    let other = try await tasks.create(TaskRecord(origin: TaskRecord.chatOrigin, goal: "g"), events: [.taskCreated(goal: "g", origin: TaskRecord.chatOrigin)])
    _ = try await tasks.update(other.id) { $0.status = .waiting; return [] }
    let done = try await store.add(RoutineDraft(name: "ran", prompt: "ran", schedule: .once(noon.addingTimeInterval(60)), taskID: other.id), now: noon, system: utc)
    try await store.attach(try await store.settle(done.id, slot: done.nextAt!, next: nil, kind: .ran, note: "", now: noon.addingTimeInterval(61))!, task: other.id)
    _ = try await store.add(RoutineDraft(name: "again", prompt: "again", schedule: .once(noon.addingTimeInterval(9_000)), taskID: other.id), now: noon, system: utc)
    try await store.reconcile(now: noon.addingTimeInterval(500))
    #expect(try await store.routine(done.id)?.status == .done)
}

@Test func aPersonsRunNowAlwaysRunsRecordsItsRunAndNeverOverlapsOneStillGoing() async throws {
    let database = try RickDatabase.inMemory()
    let store = RoutineStore(database: database), tasks = TaskStore(database: database), delegate = StoppingDelegate()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-run-now-\(UUID().uuidString).txt")
    try Data("one".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let watching = try await store.add(draft(schedule: .every(seconds: 3600), check: .fileChanged(path: file.path)), now: noon, system: utc)
    try await store.setEnabled(watching.id, false, now: noon, system: utc)
    let started = try await store.startNow(watching.id, via: delegate, now: noon.addingTimeInterval(5))
    #expect(started.id == "t_new" && delegate.startedRoutines == [watching.id], "nothing changed in the file, and it is switched off, and it still runs")
    let run = try #require(try await store.runs(of: watching.id).first)
    #expect(run.kind == .ran && run.taskID == "t_new" && run.note == "Run now." && run.slotAt == noon.addingTimeInterval(5))
    // The task the run started is still going, so a second run would overlap it.
    let task = try await tasks.create(TaskRecord(id: "t_new", origin: Routine.origin, goal: "g"), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    #expect(task.id == "t_new")
    await #expect(throws: RoutineError.self) { _ = try await store.startNow(watching.id, via: delegate, now: noon.addingTimeInterval(9)) }
    #expect(try await store.runs(of: watching.id).count == 1 && delegate.startedRoutines.count == 1)
    let reminder = try await store.add(RoutineDraft(name: "Call", prompt: "", schedule: .once(noon.addingTimeInterval(60)), zone: "UTC", action: .remind), now: noon, system: utc)
    await #expect(throws: RoutineError.self) { _ = try await store.startNow(reminder.id, via: delegate, now: noon) }
}

@Test func mailAndMessagesChecksRoundTripValidateAndOldChecksStillDecode() async throws {
    let store = RoutineStore(database: try .inMemory())
    for check in [RoutineCheck.mailChanged(query: "budget"), .mailChanged(query: nil), .messagesChanged(query: "sam")] {
        let routine = try await store.add(draft(check: check), now: noon)
        #expect(try await store.routine(routine.id)?.check == check)
    }
    await #expect(throws: RoutineError.self) { try await store.add(draft(check: .mailChanged(query: String(repeating: "x", count: RoutineCheck.maxQuery + 1))), now: noon) }
    #expect(RoutineCheck.mailChanged(query: "a").fingerprint() == nil && RoutineCheck.messagesChanged(query: nil).summary.contains("messages"))
    let old = try JSONDecoder().decode(RoutineCheck.self, from: Data(#"{"calendarChanged":{"hours":12}}"#.utf8))
    #expect(old == .calendarChanged(hours: 12))
    #expect(try JSONDecoder().decode(RoutineCheck.self, from: Data(#"{"taskFinished":{}}"#.utf8)) == .taskFinished)
}
