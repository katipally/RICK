import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)

private func parked(_ tasks: TaskStore, status: TaskStatus = .waiting) async throws -> TaskRecord {
    let task = try await tasks.create(TaskRecord(origin: "cli", goal: "g"), events: [.taskCreated(goal: "g", origin: "cli")])
    _ = try await tasks.update(task.id) { $0.status = status; return [] }
    return task
}

private func add(_ waits: WaitStore, _ task: TaskRecord, now: Date = noon, hours: Double = 24) async throws -> WaitRecord {
    try await waits.add(task: task.id, kind: "fileExists", spec: "{}", summary: "a file", deadline: now.addingTimeInterval(hours * 3600), checkEvery: 5, now: now)
}

@Test func nothingWaitingIsEmptyAndAnUnknownWaitIsNil() async throws {
    let waits = WaitStore(database: try .inMemory())
    #expect(try await waits.list().isEmpty)
    #expect(try await waits.due(now: noon).isEmpty)
    #expect(try await waits.wait("w_x") == nil)
    #expect(try await waits.end("w_x", .met, result: "x") == false)
    try await waits.reconcile()
}

@Test func aWaitRowThatCannotBeReadIsSkippedAndTheOthersStillComeDue() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let task = try await parked(tasks)
    let bad = try await add(waits, task), good = try await add(waits, task)
    try await database.writer.write { db in try db.execute(sql: "UPDATE waits SET created_at = 'garbage' WHERE id = ?", arguments: [bad.id]) }
    #expect(try await waits.due(now: noon.addingTimeInterval(6)).map(\.id) == [good.id])
    #expect(try await waits.pending(of: task.id).map(\.id) == [good.id])
    #expect(try await waits.list().map(\.id) == [good.id])
}

@Test func aWaitIsOnlyCheckedOnceItsTaskHasParkedAndItsTimeHasCome() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let running = try await parked(tasks, status: .running), waiting = try await parked(tasks)
    let early = try await add(waits, running), later = try await add(waits, waiting)
    #expect(try await waits.due(now: noon.addingTimeInterval(4)).isEmpty)
    #expect(try await waits.due(now: noon.addingTimeInterval(6)).map(\.id) == [later.id], "a task still running has not stopped to wait, so its wait cannot fire yet")
    _ = try await tasks.update(running.id) { $0.status = .waiting; return [] }
    #expect(try await Set(waits.due(now: noon.addingTimeInterval(6)).map(\.id)) == [early.id, later.id])
    #expect(try await waits.due(now: noon.addingTimeInterval(6), limit: 1).count == 1)
    try await waits.reschedule(later.id, every: 60, failures: 0, now: noon.addingTimeInterval(6))
    #expect(try await waits.due(now: noon.addingTimeInterval(30)).map(\.id) == [early.id])
}

@Test func theDeadlineMakesAWaitDueEvenIfItsNextCheckIsLater() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let task = try await parked(tasks)
    let wait = try await add(waits, task, hours: 1)
    try await waits.reschedule(wait.id, every: 900, failures: 5, now: noon.addingTimeInterval(3000))
    #expect(try await waits.due(now: noon.addingTimeInterval(3601)).map(\.id) == [wait.id])
}

@Test func aWaitEndsExactlyOnce() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let wait = try await add(waits, try await parked(tasks))
    #expect(try await waits.end(wait.id, .met, result: "it happened", now: noon) == true)
    #expect(try await waits.end(wait.id, .timedOut, result: "late", now: noon) == false)
    let ended = try await waits.wait(wait.id)
    #expect(ended?.state == .met && ended?.result == "it happened")
    #expect(try await waits.due(now: noon.addingTimeInterval(99_999)).isEmpty)
}

@Test func limitsPerTaskAndInTotalAreEnforcedAndEndedWaitsFreeTheirSlot() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let one = try await parked(tasks)
    var ids: [String] = []
    for _ in 0..<WaitStore.perTask { ids.append(try await add(waits, one).id) }
    await #expect(throws: AgendaError.self) { _ = try await add(waits, one) }
    try await waits.end(ids[0], .cancelled, result: "")
    #expect(try await add(waits, one).state == .pending)
    for _ in 0..<((WaitStore.total - WaitStore.perTask) / WaitStore.perTask) { let other = try await parked(tasks); for _ in 0..<WaitStore.perTask { _ = try await add(waits, other) } }
    let last = try await parked(tasks)
    await #expect(throws: AgendaError.self) { _ = try await add(waits, last) }
}

@Test func cancellingAndReconcilingEndOnlyWhatNothingCouldResume() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let live = try await parked(tasks), done = try await parked(tasks, status: .completed)
    let kept = try await add(waits, live), orphan = try await add(waits, done)
    let ghost = try await waits.add(task: "no-such-task", kind: "fileExists", spec: "{}", summary: "x", deadline: noon.addingTimeInterval(60), checkEvery: 5, now: noon)
    try await waits.reconcile(now: noon)
    #expect(try await waits.wait(kept.id)?.state == .pending)
    #expect(try await waits.wait(orphan.id)?.state == .cancelled)
    #expect(try await waits.wait(ghost.id)?.state == .cancelled)
    #expect(try await waits.cancelAll(of: live.id, reason: "stopped", now: noon) == 1)
    #expect(try await waits.pending(of: live.id).isEmpty)
}

@Test func waitsSurviveARestartOfTheDatabase() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rick-waits-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    var id = ""
    do {
        let database = try await RickDatabase.open(directory: directory)
        let tasks = TaskStore(database: database)
        let task = try await parked(tasks)
        id = try await add(WaitStore(database: database), task).id
    }
    let reopened = try await RickDatabase.open(directory: directory)
    #expect(try await WaitStore(database: reopened).due(now: noon.addingTimeInterval(10)).map(\.id) == [id])
}

@Test func endedWaitsAreTrimmedToTheNewest() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    let task = try await parked(tasks)
    for number in 0..<(WaitStore.keptEndedLimit + 20) {
        let wait = try await add(waits, task, now: noon.addingTimeInterval(Double(number)))
        try await waits.end(wait.id, .met, result: "n\(number)", now: noon.addingTimeInterval(Double(number)))
    }
    _ = try await add(waits, task, now: noon.addingTimeInterval(1000))
    #expect(try await waits.list(limit: 1000).count <= WaitStore.keptEndedLimit + 1)
}

@Test func theNextTimeIsTheEarlierOfACheckOrADeadlineOverPendingWaitsOnly() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database)
    #expect(try await waits.nextDue() == nil)
    let task = try await parked(tasks)
    let slow = try await add(waits, task, hours: 24)
    #expect(try await waits.nextDue() == noon.addingTimeInterval(5), "the first check comes before the deadline")
    try await waits.reschedule(slow.id, every: 900, failures: 1, now: noon)
    let soon = try await add(waits, task, hours: 0.001)
    #expect(try await waits.nextDue() == noon.addingTimeInterval(3.6), "a deadline can come before the next check")
    _ = try await waits.end(soon.id, .cancelled, result: "x")
    #expect(try await waits.nextDue() == noon.addingTimeInterval(900))
    _ = try await waits.end(slow.id, .met, result: "x")
    #expect(try await waits.nextDue() == nil)
}

@Test func aFollowUpKeepsItsTaskParkedAndEndingTheTaskDismissesIt() async throws {
    let database = try RickDatabase.inMemory()
    let waits = WaitStore(database: database), tasks = TaskStore(database: database), agenda = AgendaStore(writer: database.writer)
    let task = try await parked(tasks)
    #expect(try await waits.parked(on: task.id).isEmpty)
    let followUp = try await agenda.add(AgendaDraft(kind: .followUp, title: "Ask how it went", note: "Ask", cadence: .once(noon.addingTimeInterval(3600)), taskID: task.id), now: noon)
    let wait = try await add(waits, task)
    #expect(try await waits.parked(on: task.id) == ["a file", "your follow-up: Ask how it went"], "a task with only a follow-up is parked too")
    #expect(try await waits.cancelAll(of: task.id, reason: "stopped", now: noon) == 2)
    #expect(try await waits.parked(on: task.id).isEmpty)
    #expect(try await agenda.item(followUp.id)?.status == .dismissed)
    #expect(try await waits.wait(wait.id)?.state == .cancelled)
}

@Test func recoverDismissesAFollowUpWhoseTaskEnded() async throws {
    let database = try RickDatabase.inMemory()
    let tasks = TaskStore(database: database), agenda = AgendaStore(writer: database.writer)
    let alive = try await parked(tasks), ended = try await parked(tasks, status: .completed)
    let keeps = try await agenda.add(AgendaDraft(kind: .followUp, title: "keeps", note: "p", cadence: .once(noon.addingTimeInterval(900)), taskID: alive.id), now: noon)
    let drops = try await agenda.add(AgendaDraft(kind: .followUp, title: "drops", note: "p", cadence: .once(noon.addingTimeInterval(900)), taskID: ended.id), now: noon)
    _ = try await agenda.recover(now: noon, isLive: { _ in false })
    #expect(try await agenda.item(keeps.id)?.status == .open)
    #expect(try await agenda.item(drops.id)?.status == .dismissed)
}
