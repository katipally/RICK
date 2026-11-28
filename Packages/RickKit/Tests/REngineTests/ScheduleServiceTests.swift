import Foundation
import os
import RChat
import RHome
import RStore
import RTools
import Testing
@testable import REngine

private let start = try! Date("2026-11-02T07:59:00Z", strategy: .iso8601)

private struct Stores {
    let fired = OSAllocatedUnfairLock(initialState: [[String]]())
}

@MainActor private func rig(_ time: TestTime, _ stores: Stores) async throws -> Rig {
    let rig = try Rig(time: time) { host in
        host.fireReminders = { due, _ in stores.fired.withLock { $0.append(due.map(\.name)) } }
    }
    _ = await rig.engine.makeScheduler()
    return rig
}

@MainActor private func service(_ rig: Rig, _ stores: Stores, _ time: TestTime, taskID: TaskID? = nil) throws -> ScheduleService {
    ScheduleService(waits: try #require(rig.host.waits), routines: try #require(rig.host.routines), tasks: rig.store, taskID: taskID, now: time.clock, zone: { time.zone })
}

@Test @MainActor func aFollowUpParksTheTaskAndContinuesItWithTheNoteOnlyWhenItsTimeComes() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let waits = try #require(rig.host.waits), routines = try #require(rig.host.routines), tasks = rig.store
    rig.script("later") { job, _, c in
        if job.prompt.contains("[The wait you set") { c.yield(.textSnapshot("Continued.")); c.yield(.stop(.endTurn)); return }
        let entry = try await ScheduleService(waits: waits, routines: routines, tasks: tasks, taskID: job.taskID, now: time.clock).add(ScheduleRequest(kind: .followUp, note: "check the build", when: start.addingTimeInterval(7200)))
        c.yield(.textSnapshot("Set \(entry.id)"))
        c.yield(.stop(.endTurn))
    }
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "later", options: RunOptions(surface: "cli:test"))) else { throw EngineError(.internalError, "no task") }
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .waiting })
    let before = rig.book.prompts.count
    time.advance(7100)
    await rig.engine.tick()
    #expect(try await rig.store.task(record.id)?.status == .waiting && rig.book.prompts.count == before, "nothing runs, and no model is called, before the time")
    time.advance(200)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    let resumed = try #require(rig.book.prompts.last)
    #expect(resumed.contains("[The wait you set for") && resumed.contains("The time has come.") && resumed.contains("check the build"))
    #expect(try await routines.page(.finished, now: time.clock()).map(\.status) == [.done])
    await rig.stop()
}

@Test @MainActor func dueRemindersReachTheFiringFunctionOnceAndOnesMissedWhileAsleepComeTogetherInTheOrderTheyWereDue() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let routines = try #require(rig.host.routines)
    for (title, after) in [("later", 7_200.0), ("soon", 60), ("tomorrow", 86_400)] {
        _ = try await routines.add(RoutineDraft(name: title, prompt: "", schedule: .once(start.addingTimeInterval(after)), action: .remind), now: start)
    }
    await rig.engine.tick()
    #expect(stores.fired.withLock { $0 }.isEmpty)
    time.advance(3 * 3600)
    await rig.engine.tick()
    await rig.engine.tick()
    #expect(stores.fired.withLock { $0 } == [["soon", "later"]], "once, soonest first, and the future one stays")
    #expect(try await routines.nextDue() == start.addingTimeInterval(86_400), "the two that fired stay open for the person to finish; only tomorrow's is still to fire")
    await rig.stop()
}

@Test @MainActor func aReminderIsShownWithNoTaskWhileAPromptDueAtTheSameTimeRunsAsOneAndOnceItemsEndOrWait() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let routines = try #require(rig.host.routines)
    rig.script("Summarize") { _, _, c in c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)) }
    let remind = try await routines.add(RoutineDraft(name: "Stretch", prompt: "", schedule: .once(start.addingTimeInterval(60)), action: .remind), now: start)
    let prompt = try await routines.add(RoutineDraft(name: "Digest", prompt: "Summarize my calendar", schedule: .once(start.addingTimeInterval(60))), now: start)
    time.advance(120)
    await rig.engine.tick()
    #expect(stores.fired.withLock { $0 } == [["Stretch"]], "only the reminder reaches the firing function")
    #expect(await waitUntil { (try? await rig.store.recent(limit: 10).filter { $0.origin == Routine.origin }.first?.status) == .completed })
    #expect(try await rig.store.recent(limit: 10).filter { $0.origin == Routine.origin }.count == 1, "only the prompt started a task")
    let shown = try #require(try await routines.routine(remind.id))
    #expect(shown.status == .open && shown.notifiedAt != nil && shown.isDue(at: time.clock()), "a surfaced reminder waits for the person")
    let ran = try #require(try await routines.routine(prompt.id))
    #expect(ran.status == .done && ran.completedAt != nil, "a once prompt that ran is finished")
    await rig.stop()
}

@Test @MainActor func aOnceReminderSurvivesTheMacChangingZoneBeforeItFires() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let routines = try #require(rig.host.routines)
    _ = try await routines.add(RoutineDraft(name: "Call", prompt: "", schedule: .once(start.addingTimeInterval(3_600)), action: .remind), now: start, system: TimeZone(identifier: "Asia/Tokyo")!)
    await rig.engine.tick()
    time.advance(3_700)
    await rig.engine.tick()
    #expect(stores.fired.withLock { $0 } == [["Call"]])
    await rig.stop()
}

@Test @MainActor func aReminderStillToFireSurvivesTheEngineRestartingAndOneAlreadyFiredDoesNotRepeat() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let routines = try #require(rig.host.routines)
    _ = try await routines.add(RoutineDraft(name: "first", prompt: "", schedule: .once(start.addingTimeInterval(60)), action: .remind), now: start)
    _ = try await routines.add(RoutineDraft(name: "second", prompt: "", schedule: .once(start.addingTimeInterval(7_200)), action: .remind), now: start)
    time.advance(120)
    await rig.engine.tick()
    await rig.engine.shutdown()
    let second = Engine(host: rig.host)
    _ = await second.makeScheduler().recover()
    time.advance(3 * 3600)
    await second.tick()
    #expect(stores.fired.withLock { $0 } == [["first"], ["second"]])
    await second.shutdown()
    try? FileManager.default.removeItem(at: rig.home.root)
}

@Test @MainActor func theServiceAddsListsAndCancelsAllKindsAndShowsTheNextFireTimes() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let chat = try service(rig, stores, time)
    let day = start.addingTimeInterval(86_400)
    let remind = try await chat.add(ScheduleRequest(kind: .remind, title: "Call the vet", note: "You said Friday", when: day, repeats: "daily"))
    #expect(remind.id.hasPrefix("r_") && remind.next.count == 3 && remind.next[1].timeIntervalSince(remind.next[0]) == 86_400)
    let routine = try await chat.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my calendar", when: day, repeats: "weekdays"))
    #expect(routine.id.hasPrefix("r_") && routine.next.count == 3)
    #expect(try await chat.list().map(\.id).sorted() == [remind.id, routine.id].sorted())
    await #expect(throws: ChatError.self) { try await chat.add(ScheduleRequest(kind: .followUp, note: "x", when: day)) }
    await #expect(throws: ChatError.self) { try await chat.add(ScheduleRequest(kind: .remind, title: "x", when: day.addingTimeInterval(400 * 86_400))) }
    #expect(try await chat.entry(remind.id)?.title == "Call the vet")
    #expect(try await chat.entry(routine.id)?.kind == .routine)
    #expect(try await chat.entry("rm_nothere") == nil)
    #expect(try await chat.entry("x_1") == nil)
    #expect(try await chat.cancel(remind.id)?.title == "Call the vet")
    #expect(try await chat.entry(remind.id) == nil, "a cancelled reminder is no longer live")
    #expect(try await chat.cancel(routine.id)?.title == "Digest")
    #expect(try await chat.cancel("rm_nothere") == nil)
    #expect(try await chat.list().isEmpty)
    await rig.stop()
}

@Test @MainActor func aRoutineIsEditedByIdAndOnlyWhatIsGivenChanges() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let chat = try service(rig, stores, time)
    let day = start.addingTimeInterval(86_400)
    let routine = try await chat.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my calendar", when: day, repeats: "weekdays"))
    let renamed = try #require(try await chat.edit(routine.id, ScheduleEdit(title: "Morning digest")))
    #expect(renamed.title == "Morning digest" && renamed.summary == routine.summary && renamed.next == routine.next)
    let moved = try #require(try await chat.edit(routine.id, ScheduleEdit(when: start.addingTimeInterval(3_600))))
    #expect(moved.next.first == start.addingTimeInterval(3_600) && moved.next.count == 3, "a lone time keeps the weekdays and moves the clock time")
    let prompt = try #require(try await rig.host.routines?.routine(routine.id))
    #expect(prompt.name == "Morning digest" && prompt.prompt == "Summarize my calendar")
    let hourly = try #require(try await chat.edit(routine.id, ScheduleEdit(when: start.addingTimeInterval(7_200), repeats: "every 2h")))
    #expect(hourly.summary == "Every 2 hours")
    await #expect(throws: ChatError.self) { try await chat.edit(routine.id, ScheduleEdit(when: start.addingTimeInterval(7_200))) }
    #expect(try await chat.edit("r_nothere", ScheduleEdit(title: "x")) == nil)
    #expect(try await chat.edit("rm_1", ScheduleEdit(title: "x")) == nil)
    await rig.stop()
}

@Test @MainActor func aRepeatChangedWithNoTimeKeepsTheNextRunAndOnceMakesItASingleRunAndEntriesNameTheirPattern() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let chat = try service(rig, stores, time)
    let day = start.addingTimeInterval(86_400)
    let added = try await chat.add(ScheduleRequest(kind: .remind, title: "Stretch", when: day, repeats: "weekdays"))
    let found = try await chat.entry(added.id)
    #expect(added.repeats == .weekdays && found?.repeats == .weekdays && found?.enabled == true)
    let daily = try #require(try await chat.edit(added.id, ScheduleEdit(repeats: "daily")))
    #expect(daily.repeats == .daily && daily.next.first == added.next.first)
    let once = try #require(try await chat.edit(added.id, ScheduleEdit(repeats: "once")))
    #expect(once.repeats == .once && once.summary == "once" && once.next == [added.next[0]])
    let weekly = try #require(try await chat.edit(added.id, ScheduleEdit(repeats: "weekly")))
    #expect(weekly.repeats == .weekly && weekly.next.count == 3)
    let hourly = try await chat.add(ScheduleRequest(kind: .remind, title: "Water", when: day, repeats: "every 2h"))
    let off = try await chat.setEnabled(hourly.id, false)
    let single = try await chat.add(ScheduleRequest(kind: .remind, title: "Once", when: day))
    #expect(hourly.repeats == .interval && off?.enabled == false && single.repeats == .once)
    await rig.stop()
}

@Test @MainActor func aRoutineIsSwitchedOffAndOnByIdAndItsRunsSayWhatBlockedThem() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let chat = try service(rig, stores, time)
    let routine = try await chat.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my calendar", when: start.addingTimeInterval(86_400), repeats: "weekdays"))
    #expect(try await chat.runs(of: routine.id) == [])
    #expect(try await chat.runs(of: "r_nothere") == nil)
    #expect(try await chat.setEnabled(routine.id, false)?.next.isEmpty == true)
    let off = try await chat.list().first
    #expect(off?.summary.hasPrefix("off, ") == true && off?.next.isEmpty == true)
    #expect(try await chat.setEnabled(routine.id, true)?.next.count == 3)
    #expect(try await chat.setEnabled("rm_1", true) == nil)
    #expect(try await chat.setEnabled("r_nothere", false) == nil)
    let store = try #require(rig.host.routines)
    let line = "Blocked, needs approval: Send mail to Bob. Nobody approved it, so it was skipped. Allow it for the routine, or Run now."
    let blocked = try await rig.store.create(TaskRecord(origin: Routine.origin, goal: "g", status: .completed, outcome: .completed, report: line + "\n\nNot sent."), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    let quiet = try await rig.store.create(TaskRecord(origin: Routine.origin, goal: "g", status: .completed, outcome: .completed, report: "Fine."), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    for task in [blocked, quiet] {
        let slot = try #require(try await store.routine(routine.id)?.nextAt)
        let run = try #require(try await store.settle(routine.id, slot: slot, next: slot.addingTimeInterval(60), kind: .ran, note: "", now: slot))
        try await store.attach(run, task: task.id)
    }
    let runs = try #require(try await chat.runs(of: routine.id))
    #expect(runs.map(\.result) == ["completed", line] && runs.map(\.taskID) == [quiet.id, blocked.id])
    await rig.stop()
}

@Test @MainActor func aFollowUpThatComesDueIsToldToTheAppAndItsNoteForbidsSendingAndAsksForADraft() async throws {
    let time = TestTime(start)
    let told = OSAllocatedUnfairLock(initialState: [(TaskID, String)]())
    let rig = try Rig(time: time) { host in
        host.followUpResumed = { id, note in told.withLock { $0.append((id, note)) } }
    }
    _ = await rig.engine.makeScheduler()
    let waits = try #require(rig.host.waits), routines = try #require(rig.host.routines), tasks = rig.store
    rig.script("later") { job, _, c in
        if job.prompt.contains("[The wait you set") { c.yield(.textSnapshot("Sam has not replied yet.\nDraft: Hi Sam, any news on the deck?")); c.yield(.stop(.endTurn)); return }
        _ = try await ScheduleService(waits: waits, routines: routines, tasks: tasks, taskID: job.taskID, now: time.clock).add(ScheduleRequest(kind: .followUp, note: "check if Sam replied", when: start.addingTimeInterval(7200)))
        c.yield(.textSnapshot("Set."))
        c.yield(.stop(.endTurn))
    }
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "later", options: RunOptions(surface: "cli:test"))) else { throw EngineError(.internalError, "no task") }
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .waiting })
    time.advance(7300)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    #expect(told.withLock { $0.map(\.0) } == [record.id] && told.withLock { $0.first?.1 } == "check if Sam replied")
    let resumed = try #require(rig.book.prompts.last)
    #expect(resumed.contains("Never send or post anything yourself") && resumed.contains("Draft:"))
    let report = try #require(try await rig.store.task(record.id)?.report)
    #expect(FollowUpReply.parse(report) == FollowUpReply.Parsed(statement: "Sam has not replied yet.", draft: "Hi Sam, any news on the deck?"))
    await rig.stop()
}

private final class RecordingDelegate: TaskDelegating, Sendable {
    private let calls = OSAllocatedUnfairLock(initialState: [(brief: String, userWords: String, from: TaskID?)]())
    var started: [(brief: String, userWords: String, from: TaskID?)] { calls.withLock { $0 } }
    private let ended = OSAllocatedUnfairLock(initialState: [TaskID]())
    var stopped: [TaskID] { ended.withLock { $0 } }
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary {
        calls.withLock { $0.append((brief, userWords, from)) }
        return BackgroundSummary(id: "t_run", title: "Run", status: .running)
    }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws { ended.withLock { $0.append(id) } }
}

@Test @MainActor func runNowStartsTheRoutinesPromptAsAnAttendedTaskAndIsUnavailableWithoutAChat() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let delegate = RecordingDelegate()
    let attended = ScheduleService(waits: try #require(rig.host.waits), routines: try #require(rig.host.routines), tasks: rig.store, taskID: "chat1", attended: delegate, now: time.clock, zone: { time.zone })
    let routine = try await attended.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my unread mail", when: start.addingTimeInterval(3_600), repeats: "daily"))
    let started = try #require(try await attended.runNow(routine.id))
    #expect(started.id == "t_run" && delegate.started.map(\.brief) == ["Summarize my unread mail"] && delegate.started.map(\.userWords) == [""] && delegate.started.map(\.from) == ["chat1"])
    #expect(try await attended.runNow("r_missing") == nil && delegate.started.count == 1)
    do { _ = try await service(rig, stores, time).runNow(routine.id); Issue.record("Expected unavailable") }
    catch { #expect(error.localizedDescription.contains("Run now needs a chat")) }
    #expect(delegate.started.count == 1)
    await rig.stop()
}

@Test @MainActor func runNowRecordsARunAndRefusesToOverlapOneThatIsStillGoing() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let delegate = RecordingDelegate()
    let attended = ScheduleService(waits: try #require(rig.host.waits), routines: try #require(rig.host.routines), tasks: rig.store, taskID: "chat1", attended: delegate, now: time.clock, zone: { time.zone })
    let routine = try await attended.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my unread mail", when: start.addingTimeInterval(3_600), repeats: "daily"))
    _ = try #require(try await attended.runNow(routine.id))
    let run = try #require(try await attended.runs(of: routine.id)?.first)
    #expect(run.taskID == "t_run", "the run is on the routine's list the tool shows")
    let recorded = try #require(try await rig.host.routines?.runs(of: routine.id).first)
    #expect(recorded.kind == .ran && recorded.note == "Run now." && recorded.taskID == "t_run")
    var running = TaskRecord(id: "t_run", origin: Routine.origin, goal: "Summarize my unread mail")
    running.status = .running
    _ = try await rig.store.create(running, events: [])
    do { _ = try await attended.runNow(routine.id); Issue.record("Expected a refusal while the last run is going") }
    catch { #expect(error.localizedDescription.contains("still running")) }
    let kept = try await rig.host.routines?.runs(of: routine.id).count
    #expect(delegate.started.count == 1 && kept == 1)
    await rig.stop()
}

@Test @MainActor func cancellingAPromptRoutineStopsTheTaskItStillHasGoing() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let delegate = RecordingDelegate()
    let attended = ScheduleService(waits: try #require(rig.host.waits), routines: try #require(rig.host.routines), tasks: rig.store, taskID: "chat1", attended: delegate, now: time.clock, zone: { time.zone })
    let routine = try await attended.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my unread mail", when: start.addingTimeInterval(3_600), repeats: "daily"))
    _ = try #require(try await attended.runNow(routine.id))
    var running = TaskRecord(id: "t_run", origin: Routine.origin, goal: "Summarize my unread mail")
    running.status = .running
    _ = try await rig.store.create(running, events: [])
    #expect(try await attended.cancel(routine.id)?.title == "Digest")
    #expect(delegate.stopped == ["t_run"])
    await rig.stop()
}

@Test func aRepeatLengthTooBigToCountIsRefusedNotTrapped() {
    #expect(throws: (any Error).self) { try ScheduleService.recurrence("every 9223372036854775807 days", at: start, zone: .gmt) }
}

@Test @MainActor func aTaskHoldsThreeFollowUpsAtOnceEachAtLeastTenMinutesAhead() async throws {
    let time = TestTime(start), stores = Stores()
    let rig = try await rig(time, stores)
    let routines = try #require(rig.host.routines), tasks = rig.store
    let id = TaskID("t_cap")
    _ = try await tasks.create(TaskRecord(id: id, origin: TaskRecord.backgroundOrigin, goal: "Wait", status: .running), events: [])
    let service = ScheduleService(waits: try #require(rig.host.waits), routines: routines, tasks: tasks, taskID: id, now: time.clock, zone: { time.zone })
    #expect(throws: ChatError.self) { try service.plan(ScheduleRequest(kind: .followUp, note: "soon", when: start.addingTimeInterval(300))) }
    for hours in 1...3 { _ = try await service.add(ScheduleRequest(kind: .followUp, note: "check \(hours)", when: start.addingTimeInterval(Double(hours) * 3_600))) }
    await #expect(throws: ChatError.self) { try await service.add(ScheduleRequest(kind: .followUp, note: "one more", when: start.addingTimeInterval(5 * 3_600))) }
    #expect(try await routines.followUpTimes(of: id).count == 3)
    await rig.stop()
}
