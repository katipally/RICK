import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func finished(_ store: TaskStore, at date: Date, status: TaskStatus = .completed, events: Int = 3) async throws -> TaskRecord {
    var record = TaskRecord(goal: "Goal", createdAt: date, updatedAt: date)
    record.status = status
    return try await store.create(record, events: (0..<events).map { .notice(text: "n\($0)") })
}

private func retention(keep: Int, age: TimeInterval = 90 * 24 * 3600, tombstones: Int = 10_000) -> TaskRetention {
    var policy = TaskRetention()
    policy.keepFinished = keep; policy.maxAge = age; policy.keepTombstones = tombstones
    return policy
}

private extension Array {
    func asyncCount(_ test: (Element) async throws -> Bool) async rethrows -> Int {
        var total = 0
        for element in self where try await test(element) { total += 1 }
        return total
    }
}

private func count(_ db: RickDatabase, _ table: String) throws -> Int {
    try db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)")! }
}

@Test func anEmptyStorePrunesNothing() async throws {
    #expect(try await TaskStore(database: try .inMemory()).enforceRetention() == 0)
}

@Test func onlyTheNewestFinishedTasksStayAndTheirEventsGoWithThem() async throws {
    let db = try RickDatabase.inMemory()
    let store = TaskStore(database: db, retention: retention(keep: 3))
    var ids: [TaskID] = []
    for day in 0..<10 { ids.append(try await finished(store, at: Date.now.addingTimeInterval(Double(day) - 20)).id) }
    #expect(try await store.enforceRetention() == 7)
    for id in ids.prefix(7) {
        let task = try await store.task(id), events = try await store.events(of: id).events
        #expect(task == nil && events.isEmpty)
    }
    for id in ids.suffix(3) {
        let task = try await store.task(id), events = try await store.events(of: id).events
        #expect(task != nil && events.count == 3)
    }
    #expect(try count(db, "task_events") == 9)
    #expect(try await store.enforceRetention() == 0)
}

@Test func tasksOlderThanTheMaximumAgeGoWhateverTheCount() async throws {
    let store = TaskStore(database: try .inMemory(), retention: retention(keep: 100, age: 3600))
    let old = try await finished(store, at: .now.addingTimeInterval(-7200), status: .failed)
    let recent = try await finished(store, at: .now.addingTimeInterval(-60), status: .cancelled)
    #expect(try await store.enforceRetention() == 1)
    let (oldTask, recentTask) = (try await store.task(old.id), try await store.task(recent.id))
    #expect(oldTask == nil && recentTask != nil)
}

@Test(arguments: [TaskStatus.running, .waiting, .needsApproval, .needsInput, .paused, .queued])
func unfinishedTasksAreNeverPrunedHoweverOld(status: TaskStatus) async throws {
    let store = TaskStore(database: try .inMemory(), retention: retention(keep: 0, age: 1))
    let task = try await finished(store, at: .now.addingTimeInterval(-10_000_000), status: status)
    #expect(try await store.enforceRetention() == 0)
    #expect(try await store.task(task.id) != nil)
}

@Test func theAuditLogIsUntouchedAndStillVerifies() async throws {
    let db = try RickDatabase.inMemory()
    let audit = AuditStore(database: db)
    let store = TaskStore(database: db, retention: retention(keep: 0))
    let task = try await finished(store, at: .now.addingTimeInterval(-100))
    for n in 1...5 {
        try await audit.append(AuditEntry(at: .now, phase: .decided, taskID: task.id, caller: "chat", tool: "mail", action: "send", risk: .externalEffect, summary: "s\(n)",
                                          argsDigest: "d\(n)", decision: .allowed, decidedBy: "notch", result: nil, outward: true, ref: nil, undo: nil))
    }
    #expect(try await store.enforceRetention() == 1)
    #expect(try count(db, "audit") == 5)
    #expect(try await audit.verify().isIntact)
}

@Test func creatingTasksPrunesInTheBackgroundOfTheWriteEverySixtyFourthTime() async throws {
    let db = try RickDatabase.inMemory()
    let store = TaskStore(database: db, retention: retention(keep: 10))
    for _ in 0..<130 { _ = try await finished(store, at: .now, events: 1) }
    let remaining = try count(db, "tasks")
    #expect(remaining < 130 && remaining >= 10)
}

@Test func aSubscriberBehindThePrunedEventsIsToldToReload() async throws {
    let store = TaskStore(database: try .inMemory(), retention: retention(keep: 1))
    _ = try await finished(store, at: .now.addingTimeInterval(-50))
    _ = try await finished(store, at: .now)
    try await store.enforceRetention()
    #expect(try await store.events(since: 0).truncated)
}

@Test func tombstonesAreBoundedAndTheOldestAreForgotten() async throws {
    let db = try RickDatabase.inMemory()
    let store = TaskStore(database: db, retention: retention(keep: 0, tombstones: 5))
    var ids: [TaskID] = []
    for _ in 0..<12 { ids.append(try await finished(store, at: .now.addingTimeInterval(-100)).id) }
    #expect(try await store.enforceRetention() == 12)
    #expect(try count(db, "task_tombstones") == 5)
    let remembered = try await ids.asyncCount { try await store.knows($0) }
    #expect(remembered == 5)
}

@Test func twoThousandFinishedTasksPruneToTheCapInOneTransaction() async throws {
    let db = try RickDatabase.inMemory()
    let store = TaskStore(database: db, retention: retention(keep: 500))
    try await db.writer.write { db in
        for index in 0..<2_000 {
            try db.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at, event_count, pruned_through) VALUES (?, 'chat', 'g', 'completed', '', '', 1, 0, 0, ?, ?, 0, 0)",
                           arguments: ["t\(index)", Date(timeIntervalSinceNow: Double(index) - 3000), Date(timeIntervalSinceNow: Double(index) - 3000)])
        }
    }
    #expect(try await store.enforceRetention() == 1_500)
    #expect(try count(db, "tasks") == 500)
    let (newest, boundary, kept) = (try await store.task("t1999"), try await store.task("t1499"), try await store.task("t1500"))
    #expect(newest != nil && boundary == nil && kept != nil)
}
