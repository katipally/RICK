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

@Test func seqIsOneSequenceAcrossTasksAndResumeHasNoGapsOrDuplicates() async throws {
    let store = TaskStore(database: try .inMemory())
    let a = try await started(store), b = try await started(store, goal: "Other")
    for index in 0..<10 {
        _ = try await store.update(a.id) { _ in [.notice(text: "a\(index)")] }
        _ = try await store.update(b.id) { _ in [.notice(text: "b\(index)")] }
    }
    let ofA = try await store.events(of: a.id).events, ofB = try await store.events(of: b.id).events
    let expectedA: [UInt64] = [1, 2] + (0..<10).map { UInt64(5 + 2 * $0) }
    #expect(ofA.map(\.seq) == expectedA)
    #expect((ofA + ofB).map(\.seq).sorted() == Array(1...24))
    #expect(try await store.events().events.map(\.seq) == Array(1...24))
    let tail = try await store.events(of: a.id, since: 5, limit: 4)
    #expect(tail.events.map(\.seq) == [7, 9, 11, 13] && !tail.truncated)
    #expect(try await store.events(of: a.id, since: 21).events.map(\.seq) == [23])
    #expect(try await store.events(since: 20, limit: 2).events.map(\.seq) == [21, 22])
    #expect(try await store.task(a.id)?.lastSeq == 23)
    #expect(try await store.task(b.id)?.lastSeq == 24)
}

@Test func globalSubscribeResumesAcrossTasksWithoutGapOrDuplicate() async throws {
    let store = TaskStore(database: try .inMemory())
    let a = try await started(store), b = try await started(store, goal: "Other")
    for index in 0..<3 {
        _ = try await store.update(a.id) { _ in [.notice(text: "a\(index)")] }
        _ = try await store.update(b.id) { _ in [.notice(text: "b\(index)")] }
    }
    let live = try await store.subscribe(since: 5)
    for index in 3..<6 {
        _ = try await store.update(b.id) { _ in [.notice(text: "b\(index)")] }
        _ = try await store.update(a.id) { _ in [.notice(text: "a\(index)")] }
    }
    var seen: [UInt64] = [], tasks = Set<TaskID>()
    for await event in live.events {
        seen.append(event.seq); tasks.insert(event.taskID)
        if event.seq == 16 { break }
    }
    #expect(seen == Array(6...16) && tasks == [a.id, b.id] && !live.truncated)
    let resumed = try await store.subscribe(since: 12)
    var again: [UInt64] = []
    for await event in resumed.events { again.append(event.seq); if event.seq == 16 { break } }
    #expect(again == [13, 14, 15, 16])
    let one = try await store.subscribe(a.id, since: 0)
    for await event in one.events { #expect(event.taskID == a.id); if event.seq == 16 { break } }
}

@Test func globalReplayBeyondTheBufferKeepsTheNewestAndSaysTruncated() async throws {
    let store = TaskStore(database: try .inMemory(), maxEventsPerTask: 10)
    let tasks = [try await started(store), try await started(store, goal: "Other"), try await started(store, goal: "Third")]
    for index in 0..<30 { _ = try await store.update(tasks[index % 3].id) { _ in [.textDelta(text: "\(index)")] } }
    let all = try await store.subscribe(since: 0)
    #expect(all.truncated)
    var seen: [UInt64] = []
    for await event in all.events { seen.append(event.seq); if event.seq == 36 { break } }
    #expect(seen == Array(27...36))
    let recent = try await store.subscribe(since: 30)
    #expect(!recent.truncated)
}

@Test func retentionIsPerTaskAndTruncationIsPerTaskAndGlobal() async throws {
    let store = TaskStore(database: try .inMemory(), maxEventsPerTask: 5)
    let busy = try await started(store), quiet = try await started(store, goal: "Quiet")
    for index in 0..<20 { _ = try await store.update(busy.id) { _ in [.textDelta(text: "\(index)")] } }
    #expect(try await store.events(of: busy.id).events.count == 5)
    #expect(try await store.events(of: quiet.id).events.map(\.seq) == [3, 4])
    #expect(try await store.events(of: quiet.id).truncated == false)
    #expect(try await store.events(of: busy.id, since: 0).truncated)
    #expect(try await store.events(since: 0).truncated)
    #expect(try await store.events(since: 19).truncated == false)
}

private func counters(_ db: Database, _ id: String?) throws -> [Int64] {
    let row = try Row.fetchOne(db, sql: id == nil ? "SELECT last_seq, 0, pruned_through FROM event_clock" : "SELECT last_seq, event_count, pruned_through FROM tasks WHERE id = ?", arguments: id.map { [$0] } ?? [])!
    return [row[0], row[1], row[2]]
}

@Test func renumberingOldPerTaskSequencesKeepsOrderAndRetention() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("legacy.sqlite")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let queue = try DatabaseQueue(path: path.path)
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue, upTo: "v7_audit")
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    try await queue.write { db in
        for (id, lastSeq) in [("a", 7), ("b", 2)] {
            try db.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at) VALUES (?, 'cli', 'g', 'running', '', '', 1, 0, ?, ?, ?)", arguments: [id, lastSeq, t0, t0])
        }
        // Task a had its first 4 events pruned: it kept 5...7.
        for (task, seq, offset) in [("a", 5, 0.0), ("b", 1, 1), ("a", 6, 2), ("b", 2, 3), ("a", 7, 4)] {
            try db.execute(sql: "INSERT INTO task_events (task_id, seq, turn_id, at, v, event_json) VALUES (?, ?, 'a1', ?, 1, ?)", arguments: [task, seq, t0.addingTimeInterval(offset), #"{"notice":{"text":"\#(task)\#(seq)"}}"#])
        }
    }
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue)
    let (events, a, b, clock) = try await queue.read { db in
        (try Row.fetchAll(db, sql: "SELECT task_id, seq FROM task_events ORDER BY seq").map { ($0["task_id"] as String, $0["seq"] as Int64) },
         try counters(db, "a"), try counters(db, "b"), try counters(db, nil))
    }
    #expect(events.map(\.0) == ["a", "b", "a", "b", "a"] && events.map(\.1) == [1, 2, 3, 4, 5])
    #expect(a == [5, 3, 1] && b == [4, 2, 0] && clock == [5, 0, 1])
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
    let first = TaskStore(database: try await .open(directory: directory))
    for status in TaskStatus.allCases {
        let task = try await first.create(TaskRecord(goal: status.rawValue, status: status), events: [.taskStatus(status: status, reason: nil)])
        ids.append(task.id)
    }
    let second = TaskStore(database: try await .open(directory: directory))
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
    let database = try await RickDatabase.open(directory: directory)
    let store = TaskStore(database: database)
    let good = try await started(store), bad = try await started(store, goal: "Bad"), junk = try await started(store, goal: "Junk")
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE tasks SET outcome = 'nonsense' WHERE id = ?", arguments: [bad.id])
        try db.execute(sql: "UPDATE tasks SET status = 'running', outcome = 'nonsense' WHERE id = ?", arguments: [bad.id])
        try db.execute(sql: "UPDATE task_events SET event_json = '{\"unknownFuture\":{}}' WHERE task_id = ? AND seq = (SELECT MIN(seq) FROM task_events WHERE task_id = ?)", arguments: [junk.id, junk.id])
    }
    #expect(try await store.recent(limit: 10).map(\.id).contains(good.id))
    #expect(try await store.recent(limit: 10).map(\.id).contains(bad.id) == false)
    try await store.recoverInterrupted()
    let (status, outcome) = try await database.writer.read { db in
        let row = try #require(try Row.fetchOne(db, sql: "SELECT status, outcome FROM tasks WHERE id = ?", arguments: [bad.id]))
        return (row["status"] as String, row["outcome"] as String)
    }
    #expect(status == "failed" && outcome == "interrupted")
    let kept = try await store.events(of: junk.id).events.map(\.seq)
    #expect(kept.count == 3 && kept.first == 6)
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

@Test func aTaskHeldAtAnApprovalWhenRickDiesIsRecoveredLikeARunningOneThroughItsOwnIndex() async throws {
    let database = try RickDatabase.inMemory()
    let store = TaskStore(database: database)
    let held = try await started(store)
    _ = try await store.update(held.id) { $0.status = .needsApproval; return [.taskStatus(status: .needsApproval, reason: "approval")] }
    let plan = try await database.writer.read { db in try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM tasks WHERE status = 'needsApproval'").map { $0["detail"] as String } }
    #expect(plan.joined().contains("tasks_approving"))
    try await store.recoverInterrupted()
    let recovered = try #require(await store.task(held.id))
    #expect(recovered.status == .queued && recovered.restarts == 1)
}

@Test func replayUsesTheKeyAndRecentUsesTheIndex() async throws {
    let database = try RickDatabase.inMemory()
    try await database.writer.read { db in
        let replay = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT seq FROM task_events WHERE task_id = ? AND seq > ? ORDER BY seq LIMIT ?", arguments: ["t", 0, 10]).map { $0["detail"] as String }
        #expect(replay.joined().contains("PRIMARY KEY") && !replay.joined().contains("TEMP B-TREE"))
        let global = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT seq FROM task_events WHERE seq > ? ORDER BY seq LIMIT ?", arguments: [0, 10]).map { $0["detail"] as String }
        #expect(global.joined().contains("task_events_seq") && !global.joined().contains("TEMP B-TREE"))
        let recent = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM tasks ORDER BY updated_at DESC, id DESC LIMIT 5").map { $0["detail"] as String }
        #expect(recent.joined().contains("tasks_updated"))
        let running = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM tasks WHERE status = 'running'").map { $0["detail"] as String }
        #expect(running.joined().contains("tasks_running"))
    }
}

@Test func removingATaskTakesItsSubAgentsAndEventsRemembersTheIdsAndRefusesALiveOne() async throws {
    let store = TaskStore(database: try .inMemory())
    let root = try await started(store), child = try await store.create(TaskRecord(goal: "Child", parentID: root.id, rootID: root.id), events: [.taskStatus(status: .running, reason: nil)]), other = try await started(store, goal: "Other")
    do { _ = try await store.remove(root.id); Issue.record("a running task was removed") } catch let error as TaskStoreError { #expect(error.message.contains("Stop it first")) }
    for id in [root.id, child.id] { _ = try await store.update(id) { $0.status = .completed; return [.taskStatus(status: .completed, reason: nil)] } }
    #expect(try await store.remove(root.id) == 2)
    let gone = try await store.task(root.id), goneChild = try await store.task(child.id), kept = try await store.task(other.id), remembered = try await store.knows(root.id)
    #expect(gone == nil && goneChild == nil && kept != nil && remembered)
    #expect(try await store.events(of: root.id).events.isEmpty)
    do { _ = try await store.remove("missing"); Issue.record("an unknown task was removed") } catch let error as TaskStoreError { #expect(error.message.contains("No task")) }
}

@Test func theNewestFinishedTaskIgnoresOneOriginAndWorkInProgressAndIsReadFromTheUpdatedIndex() async throws {
    let database = try RickDatabase.inMemory(), store = TaskStore(database: database)
    #expect(try await store.lastFinished(excluding: "routine") == nil)
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    for (origin, status, offset) in [("cli", TaskStatus.completed, 1.0), ("cli", .failed, 2), ("routine", .completed, 3), ("cli", .running, 4), ("cli", .cancelled, 5)] {
        let task = try await store.create(TaskRecord(origin: origin, goal: "g"), events: [.taskCreated(goal: "g", origin: origin)])
        _ = try await store.update(task.id) { $0.status = status; $0.updatedAt = base.addingTimeInterval(offset); return [] }
    }
    #expect(try await store.lastFinished(excluding: "routine") == base.addingTimeInterval(2))
    let plan = try await database.writer.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT updated_at FROM tasks WHERE status IN ('completed', 'failed') AND origin <> ? ORDER BY updated_at DESC LIMIT 1", arguments: ["routine"]).map { $0["detail"] as String }.joined()
    }
    #expect(plan.contains("tasks_updated"))
}

@Test func aTaskOrEventWithAnUnreadableDateIsSkippedInListsAndThrowsOnItsOwn() async throws {
    let database = try RickDatabase.inMemory()
    let store = TaskStore(database: database)
    let good = try await started(store), bad = try await started(store, goal: "Bad")
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE tasks SET updated_at = 'garbage' WHERE id = ?", arguments: [bad.id])
        try db.execute(sql: "UPDATE task_events SET at = 'garbage' WHERE task_id = ? AND seq = (SELECT MIN(seq) FROM task_events WHERE task_id = ?)", arguments: [good.id, good.id])
    }
    #expect(try await store.recent(limit: 10).map(\.id) == [good.id])
    await #expect(throws: (any Error).self) { try await store.task(bad.id) }
    #expect(try await store.events(of: good.id).events.count == 1)
}