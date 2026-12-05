import Foundation
import RChat
import Testing
@testable import RStore

private func fold(_ events: [RickEvent]) -> Reply {
    var reply = Reply()
    for event in events { reply.apply(event) }
    return reply
}

private func stored(_ store: TaskStore, _ id: TaskID) async throws -> [RickEvent] {
    try await store.events(of: id, limit: 10_000).events.map(\.event)
}

/// What the chat would see from the engine: growing snapshots, a tool step between two stretches of text, then thinking.
private func conversation() -> [RickEvent] {
    var events: [RickEvent] = []
    var text = ""
    for word in ["Let", " me", " check", " the", " calendar."] { text += word; events.append(.textSnapshot(text: text)) }
    events.append(.thinkingSnapshot(text: "Need the day"))
    events.append(.toolStarted(name: "calendar", id: "t1", argument: "today"))
    events.append(.toolFinished(name: "calendar", id: "t1", status: .done, result: "2 events", ms: 120))
    for word in [" You", " have", " two", " é events."] { text += word; events.append(.textSnapshot(text: text)) }
    events.append(.thinkingSnapshot(text: "Need the day, then summarize"))
    return events
}

private func recorded(_ events: [RickEvent], end: ReplyEnd? = .complete, store: TaskStore, flushBytes: Int = 8, snapshotEvery: Int = 100) async throws -> TurnRecorder {
    let recorder = try #require(await TurnRecorder.begin(goal: "Check", store: store, interval: .seconds(3600), flushBytes: flushBytes, snapshotEvery: snapshotEvery))
    for event in events { await recorder.record(event) }
    if let end { await recorder.finish(end) } else { await recorder.flush() }
    return recorder
}

@Test func replayingTheStoredStreamGivesTheLiveReply() async throws {
    let store = TaskStore(database: try .inMemory())
    let events = conversation()
    let recorder = try await recorded(events, store: store)
    var live = fold(events)
    live.finish(.complete)
    #expect(fold(try await stored(store, recorder.taskID)) == live)
    #expect(live.text == "Let me check the calendar. You have two é events.")
    #expect(live.thinking == "Need the day, then summarize")
}

@Test func storageHoldsFewerRowsThanTheLiveStreamHasSnapshots() async throws {
    let store = TaskStore(database: try .inMemory())
    let snapshots = (1...1000).map { RickEvent.textSnapshot(text: String(repeating: "x", count: $0)) }
    let recorder = try await recorded(snapshots, store: store, flushBytes: 100)
    let rows = try await stored(store, recorder.taskID).filter { if case .textDelta = $0 { true } else { false } }
    #expect(rows.count == 10)
    #expect(fold(try await stored(store, recorder.taskID)).text.count == 1000)
}

@Test func aStreamCutOffByACrashReplaysAsAPrefixOfTheLiveReplyAndLeavesAnOpenTask() async throws {
    let store = TaskStore(database: try .inMemory())
    let events = conversation()
    let recorder = try await recorded(events, end: nil, store: store, flushBytes: 16)
    let replayed = fold(try await stored(store, recorder.taskID))
    #expect(replayed.end == nil)
    #expect(fold(events).text.hasPrefix(replayed.text) && !replayed.text.isEmpty)
    #expect(try await store.task(recorder.taskID)?.status == .running)
    try await store.recoverInterrupted()
    let recovered = try #require(await store.task(recorder.taskID))
    #expect(recovered.status == .queued && recovered.restarts == 1)
}

@Test func aCrashInsideAnOutwardToolIsFailedAndNeverRerun() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try await recorded(Array(conversation().prefix(7)), end: nil, store: store)
    _ = try await store.update(recorder.taskID) { $0.outwardAt = .now; return [] }
    try await store.recoverInterrupted()
    let record = try #require(await store.task(recorder.taskID))
    #expect(record.status == .failed && record.outcome == .interrupted && record.pendingTool == nil)
    try await store.recoverInterrupted()
    #expect(try await store.task(recorder.taskID)?.restarts == 0)
}

@Test func toolStartAndFinishAreCheckpointed() async throws {
    let store = TaskStore(database: try .inMemory())
    let events = conversation()
    let recorder = try await recorded(Array(events.prefix(7)), end: nil, store: store)
    #expect(try await store.task(recorder.taskID)?.pendingTool == "calendar")
    await recorder.record(events[7])
    await recorder.flush()
    let record = try #require(await store.task(recorder.taskID))
    #expect(record.pendingTool == nil && record.progress == "calendar finished.")
    #expect(try await stored(store, recorder.taskID).contains(.checkpoint(progress: "calendar finished.")))
}

@Test func stoppingMarksTheTaskCancelledAndEndsARunningStepAsStopped() async throws {
    let store = TaskStore(database: try .inMemory())
    let events = Array(conversation().prefix(7))
    let recorder = try await recorded(events, end: .stopped, store: store)
    let record = try #require(await store.task(recorder.taskID))
    #expect(record.status == .cancelled && record.outcome == .cancelled && record.pendingTool == nil)
    let replayed = fold(try await stored(store, recorder.taskID))
    var live = fold(events)
    live.finish(.stopped)
    #expect(replayed == live && replayed.end == .stopped)
    guard case .tool(let step) = replayed.parts.last else { Issue.record("Expected the open tool step"); return }
    #expect(step.status == .cancelled && step.result == "Stopped")
}

@Test func everyEndingFoldsBackToItself() {
    for end in [ReplyEnd.complete, .cutOff, .stopped, .interrupted, .limited, .failed("boom")] {
        var folded = Reply()
        var direct = Reply()
        for event in end.closing { folded.apply(event) }
        direct.finish(end)
        #expect(folded.end == direct.end || end == .interrupted, "\(end)")
    }
}

@Test func aTurnThatHitItsLimitIsFailedWithTheLimitReachedOutcomeAndReplaysAsLimited() async throws {
    let store = TaskStore(database: try .inMemory())
    let events = conversation()
    let recorder = try await recorded(events, end: .limited, store: store)
    let record = try #require(await store.task(recorder.taskID))
    #expect(record.status == .failed && record.outcome == .limitReached)
    var live = fold(events)
    live.finish(.limited)
    #expect(fold(try await stored(store, recorder.taskID)) == live)
}

@Test func zeroOutputCompletesWithAnEmptyReport() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try await recorded([], store: store)
    let record = try #require(await store.task(recorder.taskID))
    #expect(record.status == .completed && record.report.isEmpty)
    #expect(fold(try await stored(store, recorder.taskID)).text.isEmpty)
}

@Test func failureCarriesItsMessageIntoTheReplay() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try await recorded([.textSnapshot(text: "Par")], end: .failed("no model"), store: store)
    #expect(try await store.task(recorder.taskID)?.outcome == .failed)
    #expect(fold(try await stored(store, recorder.taskID)).end == .failed("no model"))
}

@Test func nothingIsWrittenOnceTheTaskHasEnded() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try await recorded(conversation(), store: store)
    let before = try await stored(store, recorder.taskID).count
    await recorder.record(.toolStarted(name: "late", id: "x", argument: ""))
    await recorder.finish(.stopped)
    #expect(try await stored(store, recorder.taskID).count == before)
    #expect(try await store.task(recorder.taskID)?.status == .completed)
}

@Test func resumingWithSinceNeitherLosesNorRepeatsEvents() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try await recorded(conversation(), store: store)
    let all = try await store.events(of: recorder.taskID, limit: 10_000).events
    let cut = all[all.count / 2].seq
    let head = all.filter { $0.seq <= cut }.map(\.event)
    let tail = try await store.events(of: recorder.taskID, since: cut, limit: 10_000).events
    #expect(tail.allSatisfy { $0.seq > cut } && head.count + tail.count == all.count)
    let subscription = try await store.subscribe(recorder.taskID, since: cut)
    var delivered: [EventEnvelope] = []
    for await envelope in subscription.events { delivered.append(envelope); if delivered.count == tail.count { break } }
    #expect(delivered.map(\.seq) == tail.map(\.seq))
    #expect(fold(head + delivered.map(\.event)) == fold(all.map(\.event)))
}

@Test func aHugeReplyStillReplaysWhole_evenWhenOldRowsWerePruned() async throws {
    let store = TaskStore(database: try .inMemory(), maxEventsPerTask: 60)
    var text = ""
    var events: [RickEvent] = []
    for index in 0..<600 { text += String(repeating: Character(UnicodeScalar(97 + index % 26)!), count: 512); events.append(.textSnapshot(text: text)) }
    let recorder = try await recorded(events, store: store, flushBytes: 512, snapshotEvery: 10)
    let page = try await store.events(of: recorder.taskID, limit: 10_000)
    #expect(page.events.count <= 60)
    #expect(try await store.events(of: recorder.taskID, since: 0).truncated)
    let live = fold(events)
    #expect(live.text.utf8.count == 600 * 512)
    #expect(fold(page.events.map(\.event)).text == live.text)
    #expect(try await store.task(recorder.taskID)?.report == String(live.text.prefix(4000)))
}

@Test func eventsStoredBeforeToolIdsExistStillDecode() throws {
    let old = Data(#"{"toolStarted":{"name":"computer.press","risk":"externalEffect"}}"#.utf8)
    #expect(try JSONDecoder().decode(RickEvent.self, from: old) == .toolStarted(name: "computer.press", risk: .externalEffect))
    var reply = Reply()
    reply.apply(.toolStarted(name: "computer.press", risk: .externalEffect))
    #expect(reply.parts.isEmpty)
}

@Test func chatTasksStayOutOfTheWorkerTaskList() async throws {
    let store = TaskStore(database: try .inMemory())
    _ = try await recorded([.textSnapshot(text: "Hi")], store: store)
    let worker = try await store.create(TaskRecord(goal: "Worker"), events: [])
    #expect(try await store.recent(limit: 10, excluding: TaskRecord.chatOrigin).map(\.id) == [worker.id])
    #expect(try await store.recent(limit: 10).count == 2)
}

@Test func aBackgroundTurnIsListedInActivityAndAChatTurnIsNot() async throws {
    let store = TaskStore(database: try .inMemory())
    _ = try await recorded([.textSnapshot(text: "Hi")], store: store)
    let phone = try #require(await TurnRecorder.begin(goal: "From the phone", origin: TaskRecord.backgroundOrigin, store: store))
    #expect(try await store.inbox(limit: 10).map(\.id) == [phone.taskID])
}

@Test func aChatTurnIsListedWhileItAsksForApprovalButNotWhileItAsksAQuestion() async throws {
    let store = TaskStore(database: try .inMemory())
    let approving = try await store.create(TaskRecord(origin: TaskRecord.chatOrigin, goal: "Approve", status: .needsApproval), events: [])
    _ = try await store.create(TaskRecord(origin: TaskRecord.chatOrigin, goal: "Ask", status: .needsInput), events: [])
    #expect(try await store.inbox(limit: 10).map(\.id) == [approving.id])
}

@Test func aNoticeIsStoredInTheTaskSoTheCommandLineCanReadWhichModelAnswered() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try await recorded([.notice(text: "Answered by test-model (test).")], store: store)
    #expect(try await stored(store, recorder.taskID).contains(.notice(text: "Answered by test-model (test).")))
}

@Test func aCardAndItsUpdateAreStoredInOrderAndReplayToTheSameReply() async throws {
    let store = TaskStore(database: try .inMemory())
    let tree = try WidgetTree(json: #"{"type":"card","id":"c","text":"Today","children":[{"type":"text","id":"t","text":"Standup"}]}"#)
    let events: [RickEvent] = [
        .textSnapshot(text: "Here."),
        .widget(id: "w1", tree: tree, fallback: "Today: Standup"),
        .widgetUpdate(id: "w1", patch: WidgetPatch(target: "t", node: WidgetNode(.text, text: "Moved")), fallback: "Today: Moved"),
        .textSnapshot(text: "Here. Done.")
    ]
    let recorder = try await recorded(events, store: store)
    var live = fold(events)
    live.finish(.complete)
    let replayed = try await stored(store, recorder.taskID)
    #expect(replayed.contains { if case .widget = $0 { true } else { false } } && replayed.contains { if case .widgetUpdate = $0 { true } else { false } })
    #expect(fold(replayed) == live)
    guard case .widget(let card)? = live.parts.first(where: { if case .widget = $0 { true } else { false } }) else { Issue.record("no card"); return }
    #expect(card.fallback == "Today: Moved" && card.tree.nodes.last?.text == "Moved")
}

@Test func aTurnHeldAtAnApprovalStillTakesItsTextAndItsEnd() async throws {
    let store = TaskStore(database: try .inMemory())
    let recorder = try #require(await TurnRecorder.begin(goal: "Check", store: store, interval: .seconds(3600), flushBytes: 1))
    _ = try await store.update(recorder.taskID) { $0.status = .needsApproval; return [.taskStatus(status: .needsApproval, reason: "approval")] }
    await recorder.record(.textSnapshot(text: "Waiting on you."))
    await recorder.flush()
    #expect(fold(try await stored(store, recorder.taskID)).text == "Waiting on you.")
    await recorder.finish(.stopped)
    #expect(try await store.task(recorder.taskID)?.status == .cancelled)
}
