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
    let reminders: ReminderStore
    let fired = OSAllocatedUnfairLock(initialState: [[String]]())
    init() throws { reminders = ReminderStore(database: try .inMemory()) }
}

@MainActor private func rig(_ time: TestTime, _ stores: Stores) async throws -> Rig {
    let rig = try Rig(time: time) { host in
        host.reminders = stores.reminders
        host.fireReminders = { due, _ in stores.fired.withLock { $0.append(due.map(\.title)) } }
    }
    _ = await rig.engine.makeScheduler()
    return rig
}

@MainActor private func service(_ rig: Rig, _ stores: Stores, _ time: TestTime, taskID: TaskID? = nil) throws -> ScheduleService {
    ScheduleService(reminders: stores.reminders, waits: try #require(rig.host.waits), routines: try #require(rig.host.routines), tasks: rig.store, taskID: taskID, now: time.clock, zone: { time.zone })
}

@Test @MainActor func aFollowUpParksTheTaskAndContinuesItWithTheNoteOnlyWhenItsTimeComes() async throws {
    let time = TestTime(start), stores = try Stores()
    let rig = try await rig(time, stores)
    let waits = try #require(rig.host.waits), routines = try #require(rig.host.routines), tasks = rig.store
    rig.script("later") { job, _, c in
        if job.prompt.contains("[The wait you set") { c.yield(.textSnapshot("Continued.")); c.yield(.stop(.endTurn)); return }
        let entry = try await ScheduleService(reminders: stores.reminders, waits: waits, routines: routines, tasks: tasks, taskID: job.taskID, now: time.clock).add(ScheduleRequest(kind: .followUp, note: "check the build", when: start.addingTimeInterval(7200)))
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
    #expect(try await rig.host.waits?.list().first?.state == .met)
    await rig.stop()
}

@Test @MainActor func dueRemindersReachTheFiringFunctionOnceAndOnesMissedWhileAsleepComeTogetherInTheOrderTheyWereDue() async throws {
    let time = TestTime(start), stores = try Stores()
    let rig = try await rig(time, stores)
    for (title, after) in [("later", 7_200.0), ("soon", 60), ("tomorrow", 86_400)] {
        _ = try await stores.reminders.add(ReminderDraft(title: title, dueAt: start.addingTimeInterval(after)), now: start)
    }
    await rig.engine.tick()
    #expect(stores.fired.withLock { $0 }.isEmpty)
    time.advance(3 * 3600)
    await rig.engine.tick()
    await rig.engine.tick()
    #expect(stores.fired.withLock { $0 } == [["soon", "later"]], "once, soonest first, and the future one stays")
    #expect(try await stores.reminders.nextDue() == start.addingTimeInterval(86_400), "the two that fired stay open for the person to finish; only tomorrow's is still to fire")
    await rig.stop()
}

@Test @MainActor func aReminderStillToFireSurvivesTheEngineRestartingAndOneAlreadyFiredDoesNotRepeat() async throws {
    let time = TestTime(start), stores = try Stores()
    let rig = try await rig(time, stores)
    _ = try await stores.reminders.add(ReminderDraft(title: "first", dueAt: start.addingTimeInterval(60)), now: start)
    _ = try await stores.reminders.add(ReminderDraft(title: "second", dueAt: start.addingTimeInterval(7_200)), now: start)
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

@Test @MainActor func theServiceAddsListsAndCancelsAllThreeKindsAndShowsTheNextFireTimes() async throws {
    let time = TestTime(start), stores = try Stores()
    let rig = try await rig(time, stores)
    let chat = try service(rig, stores, time)
    let day = start.addingTimeInterval(86_400)
    let remind = try await chat.add(ScheduleRequest(kind: .remind, title: "Call the vet", note: "You said Friday", when: day, repeats: "daily"))
    #expect(remind.id.hasPrefix("rm_") && remind.next.count == 3 && remind.next[1].timeIntervalSince(remind.next[0]) == 86_400)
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
    let time = TestTime(start), stores = try Stores()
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
    await #expect(throws: ChatError.self) { try await chat.edit(routine.id, ScheduleEdit(repeats: "daily")) }
    #expect(try await chat.edit("r_nothere", ScheduleEdit(title: "x")) == nil)
    #expect(try await chat.edit("rm_1", ScheduleEdit(title: "x")) == nil)
    await rig.stop()
}

@Test @MainActor func aRoutineIsSwitchedOffAndOnByIdAndItsRunsSayWhatBlockedThem() async throws {
    let time = TestTime(start), stores = try Stores()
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
    let line = "Blocked, needs approval: Send mail to Bob. Routines cannot approve on their own. Try Run now with me."
    let blocked = try await rig.store.create(TaskRecord(origin: Routine.origin, goal: "g", status: .completed, outcome: .completed, report: line + "\n\nNot sent."), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    let quiet = try await rig.store.create(TaskRecord(origin: Routine.origin, goal: "g", status: .completed, outcome: .completed, report: "Fine."), events: [.taskCreated(goal: "g", origin: Routine.origin)])
    for (task, slot) in [(blocked, 0.0), (quiet, 60.0)] {
        let run = try #require(try await store.settle(routine.id, slot: start.addingTimeInterval(slot), next: nil, kind: .ran, note: "", now: start.addingTimeInterval(slot)))
        try await store.attach(run, task: task.id)
    }
    let runs = try #require(try await chat.runs(of: routine.id))
    #expect(runs.map(\.result) == ["completed", line] && runs.map(\.taskID) == [quiet.id, blocked.id])
    await rig.stop()
}

@Test @MainActor func aFollowUpThatComesDueIsToldToTheAppAndItsNoteForbidsSendingAndAsksForADraft() async throws {
    let time = TestTime(start), stores = try Stores()
    let told = OSAllocatedUnfairLock(initialState: [(TaskID, String)]())
    let rig = try Rig(time: time) { host in
        host.reminders = stores.reminders
        host.followUpResumed = { id, note in told.withLock { $0.append((id, note)) } }
    }
    _ = await rig.engine.makeScheduler()
    let waits = try #require(rig.host.waits), routines = try #require(rig.host.routines), tasks = rig.store
    rig.script("later") { job, _, c in
        if job.prompt.contains("[The wait you set") { c.yield(.textSnapshot("Sam has not replied yet.\nDraft: Hi Sam, any news on the deck?")); c.yield(.stop(.endTurn)); return }
        _ = try await ScheduleService(reminders: stores.reminders, waits: waits, routines: routines, tasks: tasks, taskID: job.taskID, now: time.clock).add(ScheduleRequest(kind: .followUp, note: "check if Sam replied", when: start.addingTimeInterval(7200)))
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

@Test @MainActor func aTimeWaitFromTheWaitToolIsNotToldAsAFollowUp() async throws {
    let time = TestTime(start), stores = try Stores()
    let told = OSAllocatedUnfairLock(initialState: 0)
    let rig = try Rig(time: time) { host in
        host.reminders = stores.reminders
        host.followUpResumed = { _, _ in told.withLock { $0 += 1 } }
    }
    _ = await rig.engine.makeScheduler()
    let waits = try #require(rig.host.waits)
    rig.script("later") { job, _, c in
        if job.prompt.contains("[The wait you set") { c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)); return }
        let spec = WaitSpec(kind: .time, text: "ping", until: start.addingTimeInterval(600))
        guard let id = job.taskID else { return }
        _ = try await waits.add(task: id, kind: spec.kind.rawValue, spec: String(decoding: try JSONEncoder().encode(spec), as: UTF8.self), summary: "ten minutes", deadline: start.addingTimeInterval(600), checkEvery: 600, now: start)
        c.yield(.textSnapshot("Waiting."))
        c.yield(.stop(.endTurn))
    }
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "later", options: RunOptions(surface: "cli:test"))) else { throw EngineError(.internalError, "no task") }
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .waiting })
    time.advance(700)
    await rig.engine.tick()
    #expect(await waitUntil { (try? await rig.store.task(record.id)?.status) == .completed })
    #expect(told.withLock { $0 } == 0)
    #expect(try #require(rig.book.prompts.last).contains("Draft:") == false)
    await rig.stop()
}

private final class RecordingDelegate: TaskDelegating, Sendable {
    private let calls = OSAllocatedUnfairLock(initialState: [(brief: String, userWords: String, from: TaskID?)]())
    var started: [(brief: String, userWords: String, from: TaskID?)] { calls.withLock { $0 } }
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary {
        calls.withLock { $0.append((brief, userWords, from)) }
        return BackgroundSummary(id: "t_run", title: "Run", status: .running)
    }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws {}
}

@Test @MainActor func runNowStartsTheRoutinesPromptAsAnAttendedTaskAndIsUnavailableWithoutAChat() async throws {
    let time = TestTime(start), stores = try Stores()
    let rig = try await rig(time, stores)
    let delegate = RecordingDelegate()
    let attended = ScheduleService(reminders: stores.reminders, waits: try #require(rig.host.waits), routines: try #require(rig.host.routines), tasks: rig.store, taskID: "chat1", attended: delegate, now: time.clock, zone: { time.zone })
    let routine = try await attended.add(ScheduleRequest(kind: .routine, title: "Digest", note: "Summarize my unread mail", when: start.addingTimeInterval(3_600), repeats: "daily"))
    let started = try #require(try await attended.runNow(routine.id))
    #expect(started.id == "t_run" && delegate.started.map(\.brief) == ["Summarize my unread mail"] && delegate.started.map(\.userWords) == [""] && delegate.started.map(\.from) == ["chat1"])
    #expect(try await attended.runNow("r_missing") == nil && delegate.started.count == 1)
    do { _ = try await service(rig, stores, time).runNow(routine.id); Issue.record("Expected unavailable") }
    catch { #expect(error.localizedDescription.contains("Run now needs a chat")) }
    #expect(delegate.started.count == 1)
    await rig.stop()
}

@Test func aRepeatLengthTooBigToCountIsRefusedNotTrapped() {
    #expect(throws: (any Error).self) { try ScheduleService.recurrence("every 9223372036854775807 days", at: start, zone: .gmt) }
}
