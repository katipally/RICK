import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func tempDirectory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

private func started(_ store: TaskStore, goal: String = "Goal") async throws -> TaskRecord {
    try await store.create(TaskRecord(goal: goal), events: [.taskCreated(goal: goal, origin: "subagent"), .taskStatus(status: .running, reason: nil)])
}

@Test func zeroTasksAndUnknownIdsAreEmptyNotErrors() async throws {
    let store = TaskStore(database: try .inMemory())
    #expect(try await store.recent(limit: 20).isEmpty)
    #expect(try await store.task("missing") == nil)
    let page = try await store.events(of: "missing")
    #expect(page.events.isEmpty && !page.truncated)
    try await store.recoverInterrupted()
    #expect(try await store.update("missing") { _ in [] } == nil)
}

@Test func seqIsMonotonicPerTaskAndResumeFromStorageHasNoGapsOrDuplicates() async throws {
    let store = TaskStore(database: try .inMemory())
    let a = try await started(store), b = try await started(store, goal: "Other")
    for index in 0..<10 {
        _ = try await store.update(a.id) { _ in [.notice(text: "a\(index)")] }
        _ = try await store.update(b.id) { _ in [.notice(text: "b\(index)")] }
    }
    let all = try await store.events(of: a.id).events
    #expect(all.map(\.seq) == Array(1...12))
    #expect(try await store.events(of: b.id).events.map(\.seq) == Array(1...12))
    let tail = try await store.events(of: a.id, since: 5, limit: 4)
    #expect(tail.events.map(\.seq) == [6, 7, 8, 9] && !tail.truncated)
    let rest = try await store.events(of: a.id, since: 9)
    #expect(rest.events.map(\.seq) == [10, 11, 12])
    #expect(try await store.task(a.id)?.lastSeq == 12)
}

@Test func subscribeReplaysThenTailsWithoutGapOrDuplicate() async throws {
    let store = TaskStore(database: try .inMemory())
    let task = try await started(store)
    for index in 0..<5 { _ = try await store.update(task.id) { _ in [.notice(text: "old\(index)")] } }
    let subscription = try await store.subscribe(task.id, since: 4)
    for index in 0..<5 { _ = try await store.update(task.id) { _ in [.notice(text: "new\(index)")] } }
    var seen: [UInt64] = []
    for await event in subscription.events {
        seen.append(event.seq)
        if event.seq == 12 { break }
    }
    #expect(seen == Array(5...12))
    #expect(!subscription.truncated)
}

@Test func retentionBoundsEventsAndReportsTruncation() async throws {
    let store = TaskStore(database: try .inMemory(), maxEventsPerTask: 20)
    let task = try await started(store)
    for index in 0..<200 { _ = try await store.update(task.id) { _ in [.textDelta(text: "\(index)")] } }
    let page = try await store.events(of: task.id, limit: 1000)
    #expect(page.events.count == 20 && page.events.first?.seq == 183 && page.events.last?.seq == 202)
    #expect(page.truncated)
    #expect(try await store.events(of: task.id, since: 182).truncated == false)
    #expect(try await store.task(task.id)?.lastSeq == 202)
    #expect(try await store.subscribe(task.id, since: 0).truncated)
}

@Test func slowSubscriberIsDisconnectedAndResumesBySeq() async throws {
    let store = TaskStore(database: try .inMemory(), maxEventsPerTask: 5)
    let task = try await started(store)
    let slow = try await store.subscribe(task.id)
    for index in 0..<1500 { _ = try await store.update(task.id) { _ in [.textDelta(text: "\(index)")] } }
    var last: UInt64 = 0
    for await event in slow.events { #expect(event.seq == last + 1); last = event.seq }
    #expect(last > 0 && last < 1502)
    let resumed = try await store.events(of: task.id, since: last)
    #expect(resumed.truncated)
}

@Test func tasksAndEventsSurviveReopeningAndStatusesAllRoundTrip() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var ids: [String] = []
    let first = TaskStore(database: try .open(directory: directory))
    for status in TaskStatus.allCases {
        let task = try await first.create(TaskRecord(goal: status.rawValue, status: status), events: [.taskStatus(status: status, reason: nil)])
        ids.append(task.id)
    }
    let second = TaskStore(database: try .open(directory: directory))
    let listed = try await second.recent(limit: 50)
    #expect(Set(listed.map(\.status)) == Set(TaskStatus.allCases) && listed.count == 9)
    #expect(try await second.events(of: ids[0]).events.count == 1)
}

@Test func failedTransactionLeavesNeitherRowNorEvent() async throws {
    let store = TaskStore(database: try .inMemory())
    let task = try await started(store)
    struct Boom: Error {}
    do { _ = try await store.update(task.id) { record in record.progress = "half"; throw Boom() }; Issue.record("must throw") } catch is Boom {}
    #expect(try await store.task(task.id)?.progress == "No action dispatched yet.")
    #expect(try await store.events(of: task.id).events.count == 2)
    do { _ = try await store.create(task, events: []); Issue.record("duplicate id must fail") } catch {}
}

@Test func corruptRowsAreSkippedAndCorruptRunningRowsFail() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try RickDatabase.open(directory: directory)
    let store = TaskStore(database: database)
    let good = try await started(store), bad = try await started(store, goal: "Bad"), junk = try await started(store, goal: "Junk")
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE tasks SET outcome = 'nonsense' WHERE id = ?", arguments: [bad.id])
        try db.execute(sql: "UPDATE tasks SET status = 'running', outcome = 'nonsense' WHERE id = ?", arguments: [bad.id])
        try db.execute(sql: "UPDATE task_events SET event_json = '{\"unknownFuture\":{}}' WHERE task_id = ? AND seq = 1", arguments: [junk.id])
    }
    #expect(try await store.recent(limit: 10).map(\.id).contains(good.id))
    #expect(try await store.recent(limit: 10).map(\.id).contains(bad.id) == false)
    try await store.recoverInterrupted()
    let (status, outcome) = try await database.writer.read { db in
        let row = try #require(try Row.fetchOne(db, sql: "SELECT status, outcome FROM tasks WHERE id = ?", arguments: [bad.id]))
        return (row["status"] as String, row["outcome"] as String)
    }
    #expect(status == "failed" && outcome == "interrupted")
    #expect(try await store.events(of: junk.id).events.map(\.seq) == [2, 3, 4])
}

@Test func recoveryAppliesRestartPolicyInOneTransactionWithEvents() async throws {
    let store = TaskStore(database: try .inMemory())
    let quiet = try await started(store), acted = try await started(store, goal: "Acted")
    _ = try await store.update(acted.id) { $0.outwardAt = .now; return [.toolStarted(name: "computer.press", risk: .externalEffect)] }
    try await store.recoverInterrupted()
    #expect(try await store.task(quiet.id)?.status == .queued)
    let failed = try #require(await store.task(acted.id))
    #expect(failed.status == .failed && failed.outcome == .interrupted)
    #expect(try await store.events(of: acted.id).events.last?.event == .failed(message: failed.progress))
    try await store.recoverInterrupted()
    #expect(try await store.task(quiet.id)?.restarts == 1)
}

@Test func envelopeWireFormatRoundTripsEveryEvent() throws {
    let events: [RickEvent] = [.taskCreated(goal: "g", origin: "o"), .taskStatus(status: .needsApproval, reason: nil), .turnStarted(attempt: 2),
        .turnEnded(status: .failed, outcome: .interrupted), .textDelta(text: "t"), .textSnapshot(text: "s"), .thinkingDelta(text: "k"),
        .toolStarted(name: "n", risk: .externalEffect), .toolFinished(name: "n"), .checkpoint(progress: "p"), .notice(text: "x"), .failed(message: "m")]
    for (index, event) in events.enumerated() {
        let envelope = EventEnvelope(seq: UInt64(index + 1), taskID: "t", turnID: "a1", at: Date(timeIntervalSince1970: 1_700_000_000), event: event)
        let data = try EventEnvelope.encoder.encode(envelope)
        #expect(try EventEnvelope.decoder.decode(EventEnvelope.self, from: data) == envelope)
    }
    #expect(String(decoding: try EventEnvelope.encoder.encode(events[7]), as: UTF8.self).contains(#""toolStarted":{"name":"n","risk":"externalEffect"}"#))
}

@Test func replayUsesTheKeyAndRecentUsesTheIndex() async throws {
    let database = try RickDatabase.inMemory()
    try await database.writer.read { db in
        let replay = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT seq FROM task_events WHERE task_id = ? AND seq > ? ORDER BY seq LIMIT ?", arguments: ["t", 0, 10]).map { $0["detail"] as String }
        #expect(replay.joined().contains("PRIMARY KEY") && !replay.joined().contains("TEMP B-TREE"))
        let recent = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM tasks ORDER BY updated_at DESC, id DESC LIMIT 5").map { $0["detail"] as String }
        #expect(recent.joined().contains("tasks_updated"))
        let running = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM tasks WHERE status = 'running'").map { $0["detail"] as String }
        #expect(running.joined().contains("tasks_running"))
    }
}
