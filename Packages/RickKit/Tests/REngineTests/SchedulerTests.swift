import Foundation
import FoundationModels
import os
import RChat
import RHome
import RStore
import RTools
import Testing
@testable import REngine

private let start = try! Date("2026-11-02T07:59:00Z", strategy: .iso8601)
private let routinePrefix = "This is a scheduled routine"
private let utc = "UTC"

private func daily(_ name: String = "Morning", missed: MissedPolicy = .run, check: RoutineCheck? = nil, schedule: RoutineSchedule = .daily(hour: 8, minute: 0, weekdays: []), zone: String? = utc, options: RoutineOptions = RoutineOptions()) -> RoutineDraft {
    RoutineDraft(name: name, prompt: "Read my calendar", schedule: schedule, zone: zone, missed: missed, check: check, options: options)
}

@MainActor private func add(_ rig: Rig, _ draft: RoutineDraft) async throws -> Routine {
    guard case .routine(let routine) = try await rig.engine.perform(.routineAdd(draft)) else { throw EngineError(.internalError, "no routine") }
    return routine
}

@MainActor private func routineTasks(_ rig: Rig) async throws -> [TaskRecord] { try await rig.store.recent(limit: 100).filter { $0.origin == Routine.origin } }
@MainActor private func runs(_ rig: Rig, _ routine: Routine) async throws -> [RoutineRun] {
    guard let store = rig.host.routines else { return [] }
    return try await store.runs(of: routine.id)
}
@MainActor private func scheduled(_ time: TestTime, probe: WaitProbe? = nil) async throws -> Rig {
    let rig = try Rig(time: time, probe: probe)
    _ = await rig.engine.makeScheduler()
    return rig
}

final class JobNotes: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [(prompt: String, stored: Bool)]())
    var all: [(prompt: String, stored: Bool)] { state.withLock { $0 } }
    func add(_ job: TurnJob) { state.withLock { $0.append((job.prompt, job.storedPrompt)) } }
}

// MARK: routines

@Test @MainActor func aRoutineRunsAtItsTimeAsAnUnattendedTaskAndTheRunIsRecorded() async throws {
    let time = TestTime(start), rig = try await scheduled(time), notes = JobNotes()
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("Nothing on today.")); c.yield(.stop(.endTurn)) }
    let routine = try await add(rig, daily())
    await rig.engine.tick()
    #expect(try await routineTasks(rig).isEmpty, "nothing is due a minute early")
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let task = try #require(try await routineTasks(rig).first)
    #expect(task.goal == "Read my calendar" && task.origin == "routine")
    #expect(notes.all.count == 1)
    #expect(notes.all[0].stored)
    #expect(notes.all[0].prompt.hasPrefix(routinePrefix) && notes.all[0].prompt.hasSuffix("Read my calendar"))
    let run = try #require(try await runs(rig, routine).first)
    #expect(run.kind == .ran && run.taskID == task.id && run.taskStatus == .completed && run.note.isEmpty)
    #expect(try await rig.host.routines?.routine(routine.id)?.nextAt == (try Date("2026-11-03T08:00:00Z", strategy: .iso8601)))
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 1, "the same slot never starts twice")
    await rig.stop()
}

@Test @MainActor func aRoutineMissedWhileRickWasOffRunsOnceNotOncePerMissedTime() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    let hourly = try await add(rig, daily("hourly", schedule: .every(seconds: 3600)))
    time.advance(3 * 86400 + 600)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    #expect(try await routineTasks(rig).count == 1)
    let run = try #require(try await runs(rig, hourly).first)
    #expect(run.note.hasPrefix("Caught up: Rick was off or asleep for 50+ runs"))
    #expect(try await rig.host.routines?.routine(hourly.id)?.nextAt == (try Date("2026-11-05T08:59:00Z", strategy: .iso8601)), "the next time is the next one on the hour grid it was set on, not an hour from now")
    for _ in 0..<3 { await rig.engine.tick() }
    #expect(try await routineTasks(rig).count == 1)
    await rig.stop()
}

@Test @MainActor func aRoutineWithTheSkipPolicyDoesNotRunLateButNextTimeItDoes() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    let routine = try await add(rig, daily(missed: .skip))
    time.advance(61 + 3 * 3600)
    await rig.engine.tick()
    #expect(try await routineTasks(rig).isEmpty)
    let skipped = try #require(try await runs(rig, routine).first)
    #expect(skipped.kind == .skipped && skipped.note.hasPrefix("Skipped: Rick was off") && skipped.taskID == nil)
    time.now = try Date("2026-11-03T08:00:30Z", strategy: .iso8601)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    await rig.stop()
}

@Test @MainActor func aRoutineDueWhileTheModelIsOfflineWaitsAndRunsWhenItReturnsEvenWithTheSkipPolicy() async throws {
    let time = TestTime(start), offline = OSAllocatedUnfairLock(initialState: true)
    let rig = try Rig(time: time, adjust: { host in host.modelOffline = { offline.withLock { $0 } } })
    _ = await rig.engine.makeScheduler()
    rig.script(routinePrefix, say("Done."))
    let routine = try await add(rig, daily(missed: .skip))
    time.advance(61 + 3600)
    await rig.engine.tick()
    #expect(try await routineTasks(rig).isEmpty)
    let held = try await runs(rig, routine)
    #expect(held.isEmpty, "deferred, not skipped: no run is recorded while offline")
    offline.withLock { $0 = false }
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let run = try #require(try await runs(rig, routine).first)
    #expect(run.kind == .ran && run.note.hasPrefix("Ran late: it waited for the network"))
    await rig.stop()
}

@Test @MainActor func aRunStartedWhileThePreviousIsStillGoingIsSkippedAndRecorded() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, partialThenHang)
    let routine = try await add(rig, daily(schedule: .every(seconds: 60)))
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).count) == 1 })
    time.advance(61)
    await rig.engine.tick()
    time.advance(61)
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 1)
    let all = try await runs(rig, routine)
    #expect(all.map(\.kind) == [.skipped, .skipped, .ran] && all[0].note.contains("previous run was still going"))
    let id = try #require(try await routineTasks(rig).first?.id)
    _ = try await rig.engine.perform(.stop(task: id))
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) != .running })
    await rig.stop()
}

@Test @MainActor func onlyAFewRoutinesRunAtOnceAndTheRestStartAsRoomOpens() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, partialThenHang)
    for number in 0..<5 { _ = try await add(rig, daily("r\(number)", schedule: .every(seconds: 3600))) }
    time.advance(3601)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).count) == Scheduler.maxConcurrent })
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == Scheduler.maxConcurrent)
    let id = try #require(try await routineTasks(rig).first?.id)
    _ = try await rig.engine.perform(.stop(task: id))
    #expect(await waitUntil { (try? await rig.host.routines?.runningCount()) == Scheduler.maxConcurrent - 1 })
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).count) == Scheduler.maxConcurrent + 1 })
    await rig.stop()
}

/// The card a parked routine run is waiting on, once it shows.
@MainActor private func parkedCard(_ rig: Rig) async -> PendingApproval? {
    for _ in 0..<1_000 where rig.approver.pending.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
    return rig.approver.pending.first
}

@Test @MainActor func anApprovalNeededByARoutineParksTheRunAndResumesWhenTheUserApproves() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, moveFile)
    let routine = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    let card = try #require(await parkedCard(rig))
    let parked = try #require(try await routineTasks(rig).first)
    #expect(await waitUntil { (try? await rig.store.task(parked.id)?.status) == .needsApproval }, "parked on the approval, not declined")
    #expect(try await rig.host.routines?.isRunning(routine.id) == true)
    #expect(rig.approver.answer(card.id, .allowOnce, by: .phone) == .accepted)
    #expect(await waitUntil { (try? await rig.store.task(parked.id)?.status) == .completed })
    let task = try #require(try await rig.store.task(parked.id))
    #expect(task.report == "Moved report.pdf to Archive.", "approved, so nothing is blocked")
    let events = try await rig.store.events(of: task.id).events.map(\.event)
    #expect(events.contains { if case .approvalRequested = $0 { true } else { false } })
    #expect(events.contains { if case .approvalResolved(_, .allowOnce, .phone) = $0 { true } else { false } })
    let run = try #require(try await runs(rig, routine).first)
    #expect(run.taskBlocked == nil && run.skip == nil)
    await rig.stop()
}

@Test @MainActor func anApprovalTheUserDeniesSkipsThatStepAndTheRunSaysWhichAction() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, moveFile)
    let routine = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    let card = try #require(await parkedCard(rig))
    #expect(rig.approver.answer(card.id, .deny, by: .notch) == .accepted)
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let task = try #require(try await routineTasks(rig).first)
    let line = try #require(BlockedRun.note(["Move report.pdf to Archive/"]))
    #expect(task.report == line + "\n\nNot moved.")
    let run = try #require(try await runs(rig, routine).first)
    #expect(run.taskBlocked == line && run.skip == .blocked)
    let events = try await rig.store.events(of: task.id).events.map(\.event)
    #expect(events.contains { if case .approvalResolved(_, .deny, .notch) = $0 { true } else { false } })
    await rig.stop()
}

@Test @MainActor func aRoutineRunKeepsWaitingForAnAnswerUntilItsParkWindowEnds() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, moveFile)
    _ = try await add(rig, daily(options: RoutineOptions(parkMinutes: 1)))
    time.advance(61)
    await rig.engine.tick()
    _ = try #require(await parkedCard(rig))
    let task = try #require(try await routineTasks(rig).first)
    try await Task.sleep(for: .milliseconds(200))
    #expect(try await rig.store.task(task.id)?.status == .needsApproval, "the wait is its own policy's minutes, not an instant decline")
    await rig.engine.abandon([task.id])
    await rig.stop()
}

@Test @MainActor func aQuietCheckCostsNoModelCallUntilTheFileChanges() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-budget-\(UUID().uuidString).csv")
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("a".utf8).write(to: file)
    let notes = JobNotes()
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("Changed.")); c.yield(.stop(.endTurn)) }
    let routine = try await add(rig, daily(check: .fileChanged(path: file.path), schedule: .every(seconds: 3600)))
    for _ in 0..<3 { time.advance(3601); await rig.engine.tick() }
    #expect(notes.all.isEmpty)
    #expect(try await routineTasks(rig).isEmpty)
    let quiet = try await runs(rig, routine)
    #expect(quiet.count == 3 && quiet.allSatisfy { $0.kind == .quiet && $0.taskID == nil })
    try Data("a longer file".utf8).write(to: file)
    time.advance(3601)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    time.advance(3601)
    await rig.engine.tick()
    #expect(try await runs(rig, routine).first?.kind == .quiet, "the new state is the baseline, so the next check is quiet again")
    #expect(notes.all.count == 1)
    await rig.stop()
}

/// A calendar the test edits by hand, and the access the person has given.
private actor FakeCalendar: EventStoring {
    var items: [EventItem] = []
    private(set) var reads = 0
    func set(_ items: [EventItem]) { self.items = items }
    func events(from: Date, to: Date) async throws -> [EventItem] { reads += 1; return items.filter { $0.start < to && $0.end > from }.sorted { $0.start < $1.start } }
    func event(id: String) async throws -> EventItem { fatalError() }
    func addEvent(_ change: EventChange) async throws -> EventItem { fatalError() }
    func editEvent(id: String, _ change: EventChange) async throws -> EventItem { fatalError() }
    func removeEvent(id: String) async throws {}
    func reminders(includeDone: Bool) async throws -> [ReminderItem] { [] }
    func reminder(id: String) async throws -> ReminderItem { fatalError() }
    func addReminder(_ change: ReminderChange) async throws -> ReminderItem { fatalError() }
    func editReminder(id: String, _ change: ReminderChange) async throws -> ReminderItem { fatalError() }
    func removeReminder(id: String) async throws {}
}

private func meeting(_ id: String, _ title: String, in hours: Double) -> EventItem {
    EventItem(id: id, title: title, start: start.addingTimeInterval(hours * 3600), end: start.addingTimeInterval((hours + 1) * 3600))
}

@MainActor private func ticks(_ rig: Rig, _ time: TestTime, _ count: Int = 1) async {
    for _ in 0..<count { time.advance(3601); await rig.engine.tick() }
}

@Test @MainActor func aCalendarCheckCostsNoModelCallUntilTheNextDayChangesAndStaysQuietWithoutAccess() async throws {
    let time = TestTime(start), calendar = FakeCalendar(), access = OSAllocatedUnfairLock(initialState: Grant.denied)
    let rig = try Rig(time: time) { $0.routineProbe = RoutineProbe(events: calendar, grant: { _ in access.withLock { $0 } }) }
    _ = await rig.engine.makeScheduler()
    let notes = JobNotes()
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("Your day changed.")); c.yield(.stop(.endTurn)) }
    await calendar.set([meeting("a", "Standup", in: 20)])
    let routine = try await add(rig, daily(check: .calendarChanged(hours: 48), schedule: .every(seconds: 3600)))
    await ticks(rig, time, 2)
    var recorded = try await runs(rig, routine)
    #expect(recorded.count == 2 && recorded.allSatisfy { $0.kind == .quiet && $0.note.contains("Calendar access is off") })
    #expect(await calendar.reads == 0, "without access the calendar is never read, so no prompt can appear")
    access.withLock { $0 = .granted }
    await ticks(rig, time)
    #expect(try await runs(rig, routine).first?.note == "Watching from now.", "the first reading is the baseline, not a change")
    await ticks(rig, time, 2)
    recorded = try await runs(rig, routine)
    #expect(recorded.prefix(2).allSatisfy { $0.kind == .quiet && $0.note == RoutineRun.nothingChanged })
    #expect(notes.all.isEmpty)
    #expect(try await routineTasks(rig).isEmpty)
    await calendar.set([meeting("a", "Standup moved", in: 30)])
    await ticks(rig, time)
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    #expect(notes.all.count == 1)
    await ticks(rig, time)
    #expect(try await runs(rig, routine).first?.kind == .quiet && notes.all.count == 1, "the new state is the baseline")
    await rig.stop()
}

@Test @MainActor func aTaskFinishedCheckRunsTheModelOncePerFinishAndNeverOnItsOwnRuns() async throws {
    let time = TestTime(start), rig = try Rig(time: time)
    _ = await rig.engine.makeScheduler()
    let notes = JobNotes()
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("Something finished.")); c.yield(.stop(.endTurn)) }
    let routine = try await add(rig, daily(check: .taskFinished, schedule: .every(seconds: 3600)))
    @MainActor func finish(_ status: TaskStatus, at hours: Double) async throws {
        let task = try await rig.store.create(TaskRecord(origin: "cli", goal: "g"), events: [.taskCreated(goal: "g", origin: "cli")])
        _ = try await rig.store.update(task.id) { $0.status = status; $0.updatedAt = start.addingTimeInterval(hours * 3600); return [] }
    }
    try await finish(.completed, at: -5)
    await ticks(rig, time, 3)
    #expect(try await runs(rig, routine).allSatisfy { $0.kind == .quiet } && notes.all.isEmpty, "a task that finished before the first check is the baseline")
    try await finish(.running, at: 1)
    await ticks(rig, time)
    #expect(notes.all.isEmpty, "a task that is still working is not a finish")
    try await finish(.failed, at: 2)
    await ticks(rig, time)
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    #expect(notes.all.count == 1)
    await ticks(rig, time, 2)
    #expect(notes.all.count == 1, "the routine's own finished run does not start another")
    #expect(try await rig.host.routines?.routine(routine.id)?.lastRun?.kind == .quiet)
    await rig.stop()
}

@Test @MainActor func aClockSetBackNeverStartsAClaimedSlotAgain() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    _ = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    time.now = try Date("2026-11-02T06:00:00Z", strategy: .iso8601)
    await rig.engine.tick()
    time.now = try Date("2026-11-02T08:00:30Z", strategy: .iso8601)
    await rig.engine.tick()
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 1)
    await rig.stop()
}

@Test @MainActor func aRoutineThatFollowsTheMacsZoneMovesWithItAndAPinnedOneDoesNot() async throws {
    let time = TestTime(start, zone: TimeZone(identifier: "America/New_York")!), rig = try await scheduled(time)
    let follows = try await add(rig, daily("follows", zone: nil)), pinned = try await add(rig, daily("pinned", zone: "Europe/Berlin"))
    let before = try await rig.host.routines?.routine(follows.id)?.nextAt, pinnedBefore = try await rig.host.routines?.routine(pinned.id)?.nextAt
    time.zone = TimeZone(identifier: "Asia/Tokyo")!
    await rig.engine.tick()
    let after = try await rig.host.routines?.routine(follows.id)?.nextAt
    #expect(before != after)
    #expect(after == (try Date("2026-11-03T08:00:00+09:00", strategy: .iso8601)))
    #expect(try await rig.host.routines?.routine(pinned.id)?.nextAt == pinnedBefore)
    await rig.stop()
}

@Test @MainActor func aRoutineTaskThatCrashedBeforeActingRerunsOnceAndStillUnattendedAndOneThatActedIsNeverRerun() async throws {
    let time = TestTime(start), rig = try await scheduled(time), notes = JobNotes()
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("Re-checked.")); c.yield(.stop(.endTurn)) }
    let safe = try await rig.store.create(TaskRecord(origin: Routine.origin, goal: "Read my calendar"), events: [.taskCreated(goal: "Read my calendar", origin: Routine.origin)])
    let acted = try await rig.store.create(TaskRecord(origin: Routine.origin, goal: "Send the report", outwardAt: start), events: [.taskCreated(goal: "Send the report", origin: Routine.origin)])
    try await rig.store.recoverInterrupted()
    await rig.engine.resumeQueued()
    #expect(await waitUntil { (try? await rig.store.task(safe.id)?.status) == .completed })
    #expect(notes.all.count == 1)
    #expect(notes.all[0].stored)
    #expect(notes.all[0].prompt.hasPrefix(routinePrefix) && notes.all[0].prompt.contains("Resuming"))
    let failed = try #require(try await rig.store.task(acted.id))
    #expect(failed.status == .failed && failed.outcome == .interrupted)
    await rig.stop()
}

@Test @MainActor func badRoutineRequestsAreUsageErrorsNotCrashes() async throws {
    let rig = try await scheduled(TestTime(start))
    for op in [Op.routineAdd(daily(zone: "Mars/Base")), .routineAdd(daily("")), .routineSet(id: "r_none", enabled: true), .routineRemove(id: "r_none"), .routineRun(id: "r_none")] {
        await #expect(throws: EngineError.self) { _ = try await rig.engine.perform(op) }
    }
    guard case .routines(let none) = try await rig.engine.perform(.routines) else { Issue.record("no list"); return }
    #expect(none.isEmpty)
    await rig.stop()
}

@Test @MainActor func runNowStartsTheRoutineAtOnceByTheSameRules() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    let routine = try await add(rig, daily())
    _ = try await rig.engine.perform(.routineRun(id: routine.id))
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    _ = try await rig.engine.perform(.routineSet(id: routine.id, enabled: false))
    time.advance(86400)
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 1, "a routine switched off never runs")
    await rig.stop()
}

private final class SkillNotes: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String?]())
    var all: [String?] { state.withLock { $0 } }
    func add(_ job: TurnJob) { state.withLock { $0.append(job.skill) } }
}

@MainActor private func installDemoSkill(_ rig: Rig) throws {
    let folder = rig.host.skills.directory.appendingPathComponent("demo-x", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "---\nname: demo-x\ndescription: A recorded demo\n---\nDo the steps.".write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
}

/// Runs a routine with `prompt` once, with `demo-x` installed, and returns the skill its job picked and the notices its task kept.
@MainActor private func skillOfRoutine(_ prompt: String, skillIsOn: Bool = true) async throws -> (skill: String??, notices: [String]) {
    let rig = try await scheduled(TestTime(start)), notes = SkillNotes()
    defer { Task { await rig.stop() } }
    try installDemoSkill(rig)
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)) }
    let routine = try await add(rig, RoutineDraft(name: "Demo", prompt: prompt, schedule: .daily(hour: 8, minute: 0, weekdays: []), zone: utc))
    var host = rig.host
    host.skillEnabled = { _ in skillIsOn }
    let engine = Engine(host: host)
    _ = await engine.makeScheduler()
    _ = try await engine.perform(.routineRun(id: routine.id))
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let task = try #require(try await routineTasks(rig).first)
    let notices = try await rig.store.events(of: task.id).events.compactMap { if case .notice(let text) = $0.event { text } else { nil } }
    return (notes.all.first, notices)
}

@Test @MainActor func aRoutineThatOpensWithADollarSkillNameLoadsThatSkill() async throws {
    let run = try await skillOfRoutine("$demo-x Do this task now.")
    #expect(run.skill == .some("demo-x") && !run.notices.contains { $0.hasPrefix("Skill ") })
}

@Test @MainActor func aRoutineNamingAnUnknownSkillRunsWithoutItAndSaysSo() async throws {
    let run = try await skillOfRoutine("$nope Do this task now.")
    #expect(run.skill == .some(nil) && run.notices.contains("Skill nope was not found, so this task ran without it."))
}

@Test @MainActor func aRoutineNamingASkillThatIsTurnedOffRunsWithoutItAndSaysSo() async throws {
    let run = try await skillOfRoutine("$demo-x Do this task now.", skillIsOn: false)
    #expect(run.skill == .some(nil) && run.notices.contains("Skill demo-x is turned off, so this task ran without it."))
}

@Test @MainActor func aBriefTheModelWroteForATaskStartNeverPicksASkill() async throws {
    let rig = try Rig(), notes = SkillNotes()
    defer { Task { await rig.stop() } }
    try installDemoSkill(rig)
    rig.script("$demo-x") { job, _, c in notes.add(job); c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)) }
    let record = try await rig.engine.startBackground(BackgroundJob(brief: "$demo-x Sort my downloads.", userWords: "sort my downloads"))
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    #expect(notes.all == [nil])
    let notices = try await rig.store.events(of: record.id).events.compactMap { if case .notice(let text) = $0.event { text } else { nil } }
    #expect(notices.allSatisfy { !$0.hasPrefix("Skill ") })
}

@Test @MainActor func aRoutineThatMerelyContainsADollarSignPicksNoSkill() async throws {
    for prompt in ["Pay $demo-x today", "$5 for lunch", "Read my calendar"] {
        let run = try await skillOfRoutine(prompt)
        #expect(run.skill == .some(nil) && run.notices.allSatisfy { !$0.hasPrefix("Skill ") }, "\(prompt)")
    }
}

// MARK: waits

private struct Page: Fetching {
    let body: OSAllocatedUnfairLock<String>
    func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage { FetchedPage(data: Data(body.withLock { $0 }.utf8)) }
}

@MainActor private func waitToolFor(_ store: WaitStore?, _ job: TurnJob, _ approver: Approver, now: @escaping @Sendable () -> Date) -> WaitTool? {
    var system = ToolSystem()
    system.now = now
    return job.taskID.flatMap { store?.tool(system: system, approver: approver, trace: ToolTrace(), taskID: $0, caller: "cli") }
}

private func waitFor(_ json: String, _ store: WaitStore?, now: @escaping @Sendable () -> Date) -> Script {
    { job, approver, c in
        if job.prompt.contains("[The wait you set") { c.yield(.textSnapshot("Continued.")); c.yield(.stop(.endTurn)); return }
        let tool = await MainActor.run { waitToolFor(store, job, approver, now: now) }
        let said = try await tool?.call(arguments: WaitArguments(GeneratedContent(json: json))) ?? ""
        c.yield(.textSnapshot("I will wait. " + (said.hasPrefix("Waiting") ? "" : said)))
        c.yield(.stop(.endTurn))
    }
}

@MainActor private func parkedRig(_ time: TestTime, json: String, probe: WaitProbe? = nil) async throws -> (Rig, TaskRecord) {
    let rig = try await scheduled(time, probe: probe)
    rig.script("wait for it", waitFor(json, rig.host.waits, now: time.clock))
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "wait for it", options: RunOptions(surface: "cli:test"))) else { throw EngineError(.internalError, "no task") }
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .waiting })
    return (rig, record)
}

@Test @MainActor func aTaskThatSetsAWaitParksAndContinuesWhenTheFileAppearsWithNoModelCallInBetween() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-wait-\(UUID().uuidString).txt")
    defer { try? FileManager.default.removeItem(at: file) }
    let time = TestTime(start)
    let (rig, record) = try await parkedRig(time, json: #"{"kind": "file_exists", "path": "\#(file.path)"}"#)
    let parked = try #require(try await rig.store.task(record.id))
    #expect(parked.report.hasPrefix("I will wait.") && parked.progress.hasPrefix("Waiting for"))
    let before = rig.book.prompts.count
    for _ in 0..<3 { time.advance(6); await rig.engine.tick() }
    #expect(rig.book.prompts.count == before, "checking the file is code, not a model call")
    #expect(try await rig.store.task(record.id)?.status == .waiting)
    try Data("here".utf8).write(to: file)
    time.advance(6)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    let resumed = try #require(rig.book.prompts.last)
    #expect(resumed.contains("[The wait you set for") && resumed.contains("now exists") && resumed.contains("I will wait."))
    #expect(rig.book.userWords == ["wait for it", "wait for it"], "a resumed task carries what the person typed, not the model's report or the wait result")
    let wait = try #require(try await rig.host.waits?.list().first)
    #expect(wait.state == .met && wait.result?.contains("now exists") == true)
    let events = try await rig.store.events(of: record.id).events.map(\.event)
    #expect(events.contains { if case .taskStatus(.waiting, _) = $0 { true } else { false } })
    await rig.stop()
}

@Test @MainActor func aWaitThatEndsWhileTheFirstRunIsStillUnwindingStillResumesTheTask() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-wait-\(UUID().uuidString).txt")
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("here".utf8).write(to: file)
    let time = TestTime(start)
    let rig = try await scheduled(time)
    rig.script("wait for it", waitFor(#"{"kind": "file_exists", "path": "\#(file.path)"}"#, rig.host.waits, now: time.clock))
    let events = try await rig.store.subscribe().events
    let ticker = Task { @MainActor in
        for await envelope in events {
            guard case .taskStatus(.waiting, _) = envelope.event else { continue }
            time.advance(6)
            await rig.engine.tick()
        }
    }
    defer { ticker.cancel() }
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "wait for it", options: RunOptions(surface: "cli:test"))) else { throw EngineError(.internalError, "no task") }
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    #expect(rig.book.prompts.last?.contains("[The wait you set for") == true)
    await rig.stop()
}

@Test @MainActor func aWaitSurvivesTheEngineRestartingBecauseItLivesInTheDatabase() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-wait-\(UUID().uuidString).txt")
    defer { try? FileManager.default.removeItem(at: file) }
    let time = TestTime(start)
    let (rig, record) = try await parkedRig(time, json: #"{"kind": "file_exists", "path": "\#(file.path)"}"#)
    await rig.engine.shutdown()
    let second = Engine(host: rig.host)
    _ = await second.makeScheduler().recover()
    try Data("here".utf8).write(to: file)
    time.advance(6)
    await second.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    await second.shutdown()
    try? FileManager.default.removeItem(at: rig.home.root)
}

@Test @MainActor func aWaitThatNeverHappensEndsAtItsDeadlineAndTheTaskIsToldSo() async throws {
    let time = TestTime(start)
    let (rig, record) = try await parkedRig(time, json: #"{"kind": "file_exists", "path": "/private/tmp/rick-never-\#(UUID().uuidString)", "hours": 2}"#)
    time.advance(3 * 3600)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    #expect(try #require(rig.book.prompts.last).contains("did not happen within 2 hours"))
    #expect(try await rig.host.waits?.list().first?.state == .timedOut)
    await rig.stop()
}

@Test @MainActor func aPageWaitChecksSlowlyBacksOffWhenUnreachableAndFiresWhenTheTextAppears() async throws {
    let body = OSAllocatedUnfairLock(initialState: "<p>Not yet</p>")
    let time = TestTime(start)
    let (rig, record) = try await parkedRig(time, json: #"{"kind": "url_contains", "url": "https://status.example.com/", "text": "ready"}"#, probe: WaitProbe(fetcher: Page(body: body)))
    time.advance(30)
    await rig.engine.tick()
    time.advance(40)
    await rig.engine.tick()
    #expect(try await rig.store.task(record.id)?.status == .waiting)
    body.withLock { $0 = "<p>Now READY</p>" }
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    await rig.stop()
}

@Test @MainActor func cancellingAWaitOrStoppingAWaitingTaskEndsItCleanly() async throws {
    let time = TestTime(start)
    let (rig, record) = try await parkedRig(time, json: #"{"kind": "file_exists", "path": "/private/tmp/rick-never-\#(UUID().uuidString)"}"#)
    await #expect(throws: EngineError.self) { _ = try await rig.engine.perform(.resume(task: record.id, surface: "cli")) }
    _ = try await rig.engine.perform(.stop(task: record.id))
    #expect(try await rig.store.task(record.id)?.status == .cancelled)
    #expect(try await rig.host.waits?.list().first?.state == .cancelled)
    await rig.engine.tick()
    #expect(try await rig.store.task(record.id)?.status == .cancelled, "a stopped task is not brought back by its wait")

    let (second, other) = try await parkedRig(time, json: #"{"kind": "file_exists", "path": "/private/tmp/rick-never-\#(UUID().uuidString)"}"#)
    let id = try #require(try await second.host.waits?.list().first?.id)
    _ = try await second.engine.perform(.waitCancel(id: id))
    #expect(await waitUntil { (try? await second.store.task(other.id)?.status) == .completed })
    #expect(try #require(second.book.prompts.last).contains("cancelled by the user"))
    await #expect(throws: EngineError.self) { _ = try await second.engine.perform(.waitCancel(id: id)) }
    await rig.stop()
    await second.stop()
}

@Test @MainActor func aTurnThatSetsAWaitAndThenFailsLeavesNoWaitBehind() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    let store = rig.host.waits
    rig.script("wait then fail") { job, approver, _ in
        let tool = await MainActor.run { waitToolFor(store, job, approver, now: time.clock) }
        _ = try await tool?.call(arguments: WaitArguments(GeneratedContent(json: #"{"kind": "file_exists", "path": "/private/tmp/rick-never-x"}"#)))
        throw ChatError.invalidRequest("the model broke")
    }
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "wait then fail", options: RunOptions(surface: "cli:test"))) else { return }
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .failed })
    #expect(try await rig.host.waits?.pending(of: record.id).isEmpty == true)
    await rig.stop()
}

@Test @MainActor func aHardlineActionInARoutineIsRefusedAndNeverEvenAsked() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    let outcome = OSAllocatedUnfairLock(initialState: "")
    rig.script(routinePrefix) { job, approver, c in
        do { _ = try await approver.authorize(ApprovalRequest(tool: "shell", action: "run", summary: "sudo rm -rf /", risk: .system, taskID: job.taskID, caller: "routine")) }
        catch let error as ChatError { outcome.withLock { $0 = error.localizedDescription } }
        c.yield(.textSnapshot("Refused.")); c.yield(.stop(.endTurn))
    }
    _ = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    #expect(outcome.withLock { $0 }.contains("Blocked"))
    let events = try await rig.store.events(of: try #require(try await routineTasks(rig).first?.id)).events.map(\.event)
    #expect(!events.contains { if case .approvalRequested = $0 { true } else { false } })
    await rig.stop()
}

@Test @MainActor func aRoutineThatAskedForNothingHasNoBlockedLine() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Nothing on today."))
    let routine = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    #expect(try await routineTasks(rig).first?.report == "Nothing on today.")
    #expect(try await runs(rig, routine).first?.taskBlocked == nil)
    await rig.stop()
}

@Test @MainActor func aRoutineThatHitsItsTokenLimitStopsSaysWhyAndNeverContinuesByItself() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix) { _, _, c in c.yield(.textSnapshot("Read half the calendar.")); c.yield(.turnStats(rounds: 3, limit: .tokens)); c.yield(.stop(.endTurn)) }
    _ = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status.isWorking) == false })
    let report = try #require(try await routineTasks(rig).first?.report)
    #expect(report.hasPrefix(Engine.tokenStop(.tokens)) && report.contains("Read half the calendar."))
    #expect(Engine.tokenStop(.dailyTokens).contains("today's token limit"))
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 1, "nothing starts it again on its own")
    await rig.stop()
}

@Test @MainActor func theRoutinePromptStartedWithThePersonHereAsksThemAndRunsWhatTheyAllow() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script("Read my calendar", moveFile)
    let answering = rig.answering(.allowOnce)
    defer { answering.cancel() }
    let record = try await rig.engine.startBackground(BackgroundJob(brief: "Read my calendar", userWords: ""))
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    let task = try #require(try await rig.store.task(record.id))
    #expect(task.report == "Moved report.pdf to Archive.", "approved by the person, so nothing is blocked")
    let events = try await rig.store.events(of: record.id).events.map(\.event)
    #expect(events.contains { if case .approvalResolved(_, .allowOnce, .notch) = $0 { true } else { false } })
    #expect(rig.book.userWords == [""], "the routine's words grant nothing")
    await rig.stop()
}

@Test @MainActor func theLoopSleepsUntilTheNextRoutineIsDueAndAnAddedRoutineWakesIt() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    #expect(try await rig.host.routines?.nextDue() == nil)
    await rig.engine.startScheduler()
    try await Task.sleep(for: .milliseconds(200))
    let due = start.addingTimeInterval(2)
    _ = try await add(rig, daily(schedule: .once(due)))
    #expect(try await rig.host.routines?.nextDue() == due)
    try await Task.sleep(for: .milliseconds(300))
    time.advance(3)
    #expect(await waitUntil(.seconds(8)) { (try? await routineTasks(rig).first?.status) == .completed }, "an idle loop naps for up to a minute, so only the wake and the short nap after it can run this in time")
    await rig.stop()
}

@Test @MainActor func anOverdueItemThatCannotRunYetIsRetriedWithABackoffThatAnyChangeResets() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    let scheduler = await rig.engine.makeScheduler()
    #expect(await scheduler.delayUntilNextDue() == .seconds(Scheduler.idleNap))
    _ = try await add(rig, daily())
    #expect(await scheduler.delayUntilNextDue() == .seconds(60), "one nap to the next time, not a poll")
    time.advance(120)
    var naps: [Duration] = []
    for _ in 0..<6 { naps.append(await scheduler.delayUntilNextDue()) }
    #expect(naps == [5, 10, 20, 30, 30, 30].map { Duration.seconds($0) })
    await scheduler.nudge()
    #expect(await scheduler.delayUntilNextDue() == .seconds(Scheduler.retryNap))
    await rig.stop()
}

// MARK: failures

@MainActor private func remindingRig(_ time: TestTime, shown: OSAllocatedUnfairLock<[String]>) async throws -> Rig {
    let rig = try Rig(time: time) { host in host.fireReminders = { due, _ in shown.withLock { $0 += due.map(\.name) } } }
    _ = await rig.engine.makeScheduler()
    return rig
}

@MainActor private func remind(_ rig: Rig, _ names: [String]) async throws {
    let routines = try #require(rig.host.routines)
    for (number, name) in names.enumerated() {
        _ = try await routines.add(RoutineDraft(name: name, prompt: "", schedule: .once(start.addingTimeInterval(Double(60 * (number + 1)))), zone: utc, action: .remind), now: start)
    }
}

@Test @MainActor func aReminderThatFailsToClaimDoesNotHideTheOnesClaimedBeforeAndAfterIt() async throws {
    let time = TestTime(start), shown = OSAllocatedUnfairLock(initialState: [String]())
    let rig = try await remindingRig(time, shown: shown)
    try await remind(rig, ["first", "bad", "last"])
    try await rig.database.writer.write { db in
        try db.execute(sql: "CREATE TRIGGER refuse_bad BEFORE UPDATE ON routines WHEN NEW.name = 'bad' BEGIN SELECT RAISE(ABORT, 'disk said no'); END")
    }
    time.advance(600)
    await rig.engine.tick()
    #expect(shown.withLock { $0 } == ["first", "last"], "what was claimed is shown even though one claim failed")
    let routines = try #require(rig.host.routines)
    #expect(try await routines.dueReminders(now: time.now).map(\.name) == ["bad"], "the failed one stays due, to be tried again")
    try await rig.database.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse_bad") }
    await rig.engine.tick()
    #expect(shown.withLock { $0 } == ["first", "last", "bad"])
    await rig.stop()
}

@Test @MainActor func aStoreThatCannotBeReadIsRetriedOnTheBackoffNotSleptOnAsIfNothingWereScheduled() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    let scheduler = await rig.engine.makeScheduler()
    #expect(await scheduler.delayUntilNextDue() == .seconds(Scheduler.idleNap))
    try await rig.database.writer.write { db in try db.execute(sql: "ALTER TABLE routines RENAME TO routines_moved") }
    var naps: [Duration] = []
    for _ in 0..<4 { naps.append(await scheduler.delayUntilNextDue()) }
    #expect(naps == [5, 10, 20, 30].map { Duration.seconds($0) })
    try await rig.database.writer.write { db in try db.execute(sql: "ALTER TABLE routines_moved RENAME TO routines") }
    await scheduler.nudge()
    #expect(await scheduler.delayUntilNextDue() == .seconds(Scheduler.idleNap), "once it reads again the nap follows what is scheduled")
    await rig.stop()
}

@Test @MainActor func anIntervalStaysOnItsGridAcrossManyLateTicksAndAMissedStretchRunsOnceWithoutABurst() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    let hourly = try await add(rig, daily("hourly", schedule: .every(seconds: 3600)))
    let first = try #require(hourly.nextAt)
    for _ in 0..<12 {
        time.now = try #require(try await rig.host.routines?.routine(hourly.id)?.nextAt).addingTimeInterval(37)
        await rig.engine.tick()
        let next = try #require(try await rig.host.routines?.routine(hourly.id)?.nextAt)
        #expect(next > time.now && next.timeIntervalSince(first).truncatingRemainder(dividingBy: 3600) == 0, "each run being 37 seconds late moves nothing")
    }
    time.advance(10 * 86_400 + 1_000)
    let before = try await runs(rig, hourly).count
    await rig.engine.tick()
    let after = try await runs(rig, hourly)
    #expect(after.count == before + 1, "ten days of missed hours are one run")
    let next = try #require(try await rig.host.routines?.routine(hourly.id)?.nextAt)
    #expect(next > time.now && next.timeIntervalSince(first).truncatingRemainder(dividingBy: 3600) == 0)
    await rig.stop()
}

private final class FakeIndex: PersonalSearching, @unchecked Sendable {
    let change = OSAllocatedUnfairLock<PersonalChange>(initialState: .token("1:1"))
    func search(_ query: String, kinds: Set<PersonalKind>, allowed: Set<PersonalOrigin>, from: Date?, to: Date?, limit: Int) async throws -> [PersonalHit] { [] }
    func about(_ words: String, allowed: Set<PersonalOrigin>, characters: Int) async -> String? { nil }
    func changeToken(origin: PersonalOrigin, query: String?) async -> PersonalChange { change.withLock { $0 } }
}

@Test @MainActor func aMailCheckIsQuietOnAnUnchangedTokenAndWhenTheSourceIsOffAndRunsWhenMailArrives() async throws {
    let time = TestTime(start), index = FakeIndex()
    let rig = try Rig(time: time) { $0.routineProbe = RoutineProbe(events: FakeCalendar(), grant: { _ in .denied }, personal: { index }) }
    _ = await rig.engine.makeScheduler()
    let notes = JobNotes()
    rig.script(routinePrefix) { job, _, c in notes.add(job); c.yield(.textSnapshot("New mail.")); c.yield(.stop(.endTurn)) }
    let routine = try await add(rig, daily(check: .mailChanged(query: "budget"), schedule: .every(seconds: 3600)))
    await ticks(rig, time, 3)
    #expect(try await runs(rig, routine).allSatisfy { $0.kind == .quiet } && notes.all.isEmpty)
    index.change.withLock { $0 = .unavailable("Mail is off under Sources, so nothing was checked.") }
    await ticks(rig, time)
    #expect(try await runs(rig, routine).first?.note.contains("Mail is off") == true)
    index.change.withLock { $0 = .token("2:2") }
    await ticks(rig, time)
    #expect(await waitUntil { !notes.all.isEmpty })
    await rig.stop()
}

// MARK: retries, catch-up, devices, budgets

@Test @MainActor func aFailedRunIsRetriedAfterABackoffThatDoublesAndThenTheScheduleGoesOn() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix) { _, _, _ in throw ChatError.invalidRequest("the model broke") }
    let routine = try await add(rig, daily(options: RoutineOptions(retries: 2, retryBackoff: 30)))
    let tomorrow = try Date("2026-11-03T08:00:00Z", strategy: .iso8601)
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .failed })
    var current = try #require(try await rig.host.routines?.routine(routine.id))
    #expect(current.retryAttempt == 1 && current.nextAt == time.now.addingTimeInterval(30) && current.retryNext == tomorrow, "the first retry waits the backoff and remembers the schedule's own next time")

    time.advance(29)
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 1, "the retry is not due before its backoff")
    time.advance(2)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).filter { $0.status == .failed }.count) == 2 })
    var latest = try #require(try await runs(rig, routine).first)
    #expect(latest.attempt == 1 && latest.note == "Retry 1 of 2.")
    current = try #require(try await rig.host.routines?.routine(routine.id))
    #expect(current.retryAttempt == 2 && current.nextAt == time.now.addingTimeInterval(60), "each retry waits twice as long as the one before")

    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).filter { $0.status == .failed }.count) == 3 })
    latest = try #require(try await runs(rig, routine).first)
    #expect(latest.attempt == 2 && latest.note == "Retry 2 of 2.")
    current = try #require(try await rig.host.routines?.routine(routine.id))
    #expect(current.retryAttempt == 0 && current.nextAt == tomorrow, "no retries left, so the routine is back on its schedule")
    await rig.engine.tick()
    #expect(try await routineTasks(rig).count == 3)
    await rig.stop()
}

@Test @MainActor func aRoutineWithoutRetriesIsNotRetriedAfterAFailure() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix) { _, _, _ in throw ChatError.invalidRequest("the model broke") }
    let routine = try await add(rig, daily())
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .failed })
    let current = try #require(try await rig.host.routines?.routine(routine.id))
    let nextDay = try Date("2026-11-03T08:00:00Z", strategy: .iso8601)
    #expect(current.retryAttempt == 0 && current.nextAt == nextDay)
    await rig.stop()
}

@Test @MainActor func severalMissedDaysAreOneCatchUpRunThatSaysHowManyWereMissed() async throws {
    let time = TestTime(start), rig = try await scheduled(time)
    rig.script(routinePrefix, say("Done."))
    let routine = try await add(rig, daily())
    time.advance(2 * 86_400 + 600)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    #expect(try await routineTasks(rig).count == 1)
    let run = try #require(try await runs(rig, routine).first)
    #expect(run.note.hasPrefix("Caught up: Rick was off or asleep for 3 runs"), "\(run.note)")
    #expect(try await rig.host.routines?.routine(routine.id)?.nextAt == (try Date("2026-11-05T08:00:00Z", strategy: .iso8601)))
    await rig.stop()
}

@Test @MainActor func aSlotAnotherDeviceClaimedIsSkippedHereWhileARoutineThatNeedsTheMacNeverAsks() async throws {
    let time = TestTime(start), asked = OSAllocatedUnfairLock(initialState: [String]())
    let rig = try Rig(time: time, adjust: { host in host.confirmSlot = { routine, _ in asked.withLock { $0.append(routine) }; return false } })
    _ = await rig.engine.makeScheduler()
    rig.script(routinePrefix, say("Done."))
    let anywhere = try await add(rig, daily("Anywhere", options: RoutineOptions(location: .anyDevice)))
    let mac = try await add(rig, daily("Mac only"))
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let skipped = try #require(try await runs(rig, anywhere).first)
    #expect(skipped.kind == .skipped && skipped.skip == .otherDevice && skipped.taskID == nil && skipped.note == "Another device ran this slot.")
    #expect(try await runs(rig, mac).first?.kind == .ran)
    #expect(try await routineTasks(rig).map(\.goal) == ["Read my calendar"] && asked.withLock { $0 } == [anywhere.id], "only the routine that may run anywhere is put to the other devices")
    #expect(try await rig.host.routines?.routine(anywhere.id)?.nextAt == (try Date("2026-11-03T08:00:00Z", strategy: .iso8601)), "the slot is spent, so it does not come round again")
    await rig.stop()
}

@Test @MainActor func aRoutinesTokenBudgetIsOneCapForAllTheTurnsOfALongRun() async throws {
    let time = TestTime(start)
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rk" + UUID().uuidString.prefix(6), isDirectory: true)
    let rig = try Rig(root: root, time: time, adjust: { $0.home = RickHome(root: root) })
    _ = await rig.engine.makeScheduler()
    let budgets = OSAllocatedUnfairLock(initialState: [Int?]())
    let turn: Script = { job, _, c in
        budgets.withLock { $0.append(job.budget?.outputTokens) }
        c.yield(.textSnapshot("Working.\n- [ ] more"))
        c.yield(.turnStats(rounds: 1, limit: nil, usage: TurnUsage(input: 50, output: 600)))
        c.yield(.stop(.endTurn))
    }
    rig.script(routinePrefix, turn)
    rig.script("Read my calendar", turn)
    _ = try await add(rig, daily(options: RoutineOptions(tokens: 1_000, minutes: 30)))
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let task = try #require(try await routineTasks(rig).first)
    #expect(budgets.withLock { $0 } == [1_000, 400], "the second turn gets only what the first left of the run's budget")
    #expect(task.report.hasPrefix("Stopped: this routine used its token budget of 1000 output tokens across its turns"))
    let job = try #require(JobFolder(home: rig.home, taskID: task.id).job)
    #expect(job.finished && job.turns == 2 && job.outputTokens == 1_200 && job.outputCap == 1_000)
    await rig.stop()
}

@Test @MainActor func aLongRunWithinItsTokenBudgetKeepsGoingUntilItsChecklistIsDone() async throws {
    let time = TestTime(start)
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rk" + UUID().uuidString.prefix(6), isDirectory: true)
    let rig = try Rig(root: root, time: time, adjust: { $0.home = RickHome(root: root) })
    _ = await rig.engine.makeScheduler()
    let turns = OSAllocatedUnfairLock(initialState: 0)
    let turn: Script = { _, _, c in
        let number = turns.withLock { $0 += 1; return $0 }
        c.yield(.textSnapshot(number < 3 ? "Working.\n- [ ] more" : "All done.\n- [x] more"))
        c.yield(.turnStats(rounds: 1, limit: nil, usage: TurnUsage(output: 100)))
        c.yield(.stop(.endTurn))
    }
    rig.script(routinePrefix, turn)
    rig.script("Read my calendar", turn)
    _ = try await add(rig, daily(options: RoutineOptions(tokens: 1_000, minutes: 30)))
    time.advance(61)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await routineTasks(rig).first?.status) == .completed })
    let task = try #require(try await routineTasks(rig).first)
    #expect(turns.withLock { $0 } == 3 && !task.report.hasPrefix("Stopped"))
    #expect(JobFolder(home: rig.home, taskID: task.id).job?.outputTokens == 300)
    await rig.stop()
}
