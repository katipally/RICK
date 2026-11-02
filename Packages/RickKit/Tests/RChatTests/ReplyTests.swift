import Foundation
import Testing
import os
@testable import RChat

private struct TracingModel: ChatModel {
    let trace: ToolTrace
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            trace.attach { continuation.yield(.toolStep($0)) }
            Task {
                continuation.yield(.textSnapshot("Checking."))
                _ = try? await trace.run("lookup", "code", summary: { $0 }) { "found 7" }
                continuation.yield(.textSnapshot("Checking. The code is 7."))
                continuation.yield(.stop(.endTurn))
                continuation.finish()
            }
        }
    }
}

private struct SlowTailModel: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                continuation.yield(.textSnapshot("a"))
                continuation.yield(.textSnapshot("ab"))
                try? await Task.sleep(for: .milliseconds(1500))
                continuation.yield(.stop(.endTurn))
                continuation.finish()
            }
        }
    }
}

@Test func burstOfSnapshotsIsCoalescedAndTheFinalTextIsDelivered() async {
    let snapshots = (1...300).map { ModelStreamEvent.textSnapshot(String(repeating: "x", count: $0)) }
    var delivered: [String] = []
    var order: [String] = []
    for await event in ChatEngine(model: ScriptedModel(events: snapshots + [.stop(.endTurn)])).run(ModelRequest(messages: [.user("Hi")])) {
        if case .textSnapshot(let text) = event { delivered.append(text); order.append("snapshot") }
        if case .turnEnded = event { order.append("completed") }
    }
    #expect(delivered.count < 300)
    #expect(delivered.last == String(repeating: "x", count: 300))
    #expect(order.last == "completed")
}

private struct HangingModel: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.textSnapshot("a"))
            continuation.yield(.textSnapshot("ab"))
        }
    }
}

@Test func pendingTextIsDeliveredBeforeAnEventEmittedWithFlush() {
    let log = OSAllocatedUnfairLock(initialState: [String]())
    let coalescer = SnapshotCoalescer(interval: .seconds(60)) { text in log.withLock { $0.append(text) } }
    coalescer.submit("a")
    coalescer.submit("ab")
    coalescer.flush { log.withLock { $0.append("step") } }
    #expect(log.withLock { $0 } == ["a", "ab", "step"])
}

@Test(.timeLimit(.minutes(1))) func stopKeepsTheNewestSnapshotEvenWhenItWasNeverDelivered() async {
    let engine = ChatEngine(model: HangingModel())
    let consumer = Task {
        for await event in engine.run(ModelRequest(messages: [.user("Hi")])) {
            if case .textSnapshot = event { withUnsafeCurrentTask { $0?.cancel() } }
        }
    }
    await consumer.value
    while engine.latestText != "ab" { await Task.yield() }
    var reply = Reply()
    reply.apply(snapshot: engine.latestText)
    #expect(reply.text == "ab")
}

@Test func trailingSnapshotArrivesWithoutWaitingForTheNextEvent() async {
    let start = ContinuousClock.now
    var arrival: Duration?
    for await event in ChatEngine(model: SlowTailModel()).run(ModelRequest(messages: [.user("Hi")])) {
        if case .textSnapshot("ab") = event { arrival = ContinuousClock.now - start }
    }
    #expect(arrival != nil)
    #expect(arrival.map { $0 < .milliseconds(1000) } == true)
}

@Test func toolStepsStayOrderedBetweenTheTextAroundThem() async {
    let trace = ToolTrace()
    var reply = Reply()
    var kinds: [String] = []
    for await event in ChatEngine(model: TracingModel(trace: trace)).run(ModelRequest(messages: [.user("Hi")])) {
        switch event {
        case .textSnapshot(let text): reply.apply(snapshot: text); kinds.append("text")
        case .toolStarted, .toolFinished: reply.apply(event); kinds.append("step")
        default: break
        }
    }
    #expect(kinds == ["text", "step", "step", "text"])
    #expect(reply.parts.count == 3)
    guard case .text(let before) = reply.parts[0], case .tool(let step) = reply.parts[1], case .text(let after) = reply.parts[2] else {
        Issue.record("Expected text, tool, text"); return
    }
    #expect(before == "Checking.")
    #expect(step.name == "lookup" && step.argument == "code" && step.status == .done && step.result == "found 7")
    #expect(step.duration != nil)
    #expect(after == " The code is 7.")
    #expect(reply.text == "Checking. The code is 7.")
}

@Test func deniedAndFailedStepsAreRecordedWithTheirStatus() async {
    let trace = ToolTrace()
    var reply = Reply()
    for await event in ChatEngine(model: DenyingModel(trace: trace)).run(ModelRequest(messages: [.user("Hi")])) {
        reply.apply(event)
    }
    let statuses = reply.parts.compactMap { if case .tool(let step) = $0 { step.status } else { nil } }
    #expect(statuses == [.denied, .failed])
}

private struct DenyingModel: ChatModel {
    let trace: ToolTrace
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            trace.attach { continuation.yield(.toolStep($0)) }
            Task {
                _ = try? await trace.run("a") { throw ChatError.declined("No") } as Int
                _ = try? await trace.run("b") { throw ChatError.invalidRequest("Bad") } as Int
                continuation.yield(.stop(.endTurn))
                continuation.finish()
            }
        }
    }
}

@Test func snapshotsBeforeAStepStayBeforeItEvenWhenTheSnapshotGrows() {
    var reply = Reply()
    reply.apply(snapshot: "One")
    reply.apply(.started(id: "s", name: "tool", argument: ""))
    reply.apply(snapshot: "One two")
    reply.apply(.finished(id: "s", status: .done, result: "", duration: 0.5))
    reply.apply(snapshot: "One two three")
    #expect(reply.parts.count == 3)
    #expect(reply.text == "One two three")
    if case .text(let first) = reply.parts[0] { #expect(first == "One") }
}

@Test func finishingClosesStepsThatNeverEnded() {
    var reply = Reply()
    reply.apply(.started(id: "s", name: "tool", argument: ""))
    reply.finish(.stopped)
    guard case .tool(let step) = reply.parts[0] else { Issue.record("Expected a step"); return }
    #expect(step.status == .failed && step.result == "Stopped")
    #expect(reply.end == .stopped)
}

@Test func anUnavailableModelClosesAsAFailureWithItsOwnOutcome() {
    let end = ReplyEnd.unavailable("Model unavailable: no model")
    #expect(end.closing == [.failed(message: "Model unavailable: no model"), .turnEnded(status: .failed, outcome: .modelUnavailable)])
    var reply = Reply()
    for event in end.closing { reply.apply(event) }
    #expect(reply.end == .failed("Model unavailable: no model"))
}

@Test func replyBlocksRoundTripThroughJSON() throws {
    var reply = Reply()
    reply.apply(snapshot: "Before")
    reply.apply(.started(id: "s", name: "read_skill", argument: "notes/SKILL.md"))
    reply.apply(.finished(id: "s", status: .done, result: "12 characters", duration: 1.25))
    reply.apply(snapshot: "Before after")
    reply.finish(.failed("Connection lost"))
    let data = try JSONEncoder().encode(reply.blocks)
    let blocks = try JSONDecoder().decode([ContentBlock].self, from: data)
    #expect(blocks == reply.blocks)
    let restored = Reply(blocks: blocks, end: .failed("Connection lost"))
    #expect(restored.parts == reply.parts)
    #expect(restored.text == "Before after")
}

@Test func rowsStoredBeforeToolStepsStillDecode() throws {
    let old = #"[{"text":{"_0":"hello"}},{"thinking":{"_0":"hm","signature":null}}]"#
    let blocks = try JSONDecoder().decode([ContentBlock].self, from: Data(old.utf8))
    #expect(blocks == [.text("hello"), .thinking("hm", signature: nil)])
    #expect(Reply(blocks: blocks, end: .complete).text == "hello")
}

@Test func aReplySaysWhereItRanInPlainWordsAndNothingWhenItIsNotKnown() {
    let words = ["apple-local": "On device", "mlx-local": "On device", "apple-pcc": "Private Cloud", "anthropic": "Your key, Claude", "google": "Your key, Gemini"]
    for (provider, said) in words { #expect(Reply(blocks: [], end: .complete, provider: provider).ranOn == said) }
    #expect(Reply(blocks: [], end: .complete).ranOn == nil)
    #expect(Reply(blocks: [], end: .complete, provider: "something-new").ranOn == nil)
}

@Test func theAnsweringModelFollowsTheReplyThroughAFallbackAndASteer() {
    var reply = Reply()
    reply.apply(.answered(model: "claude-fable-5-1", provider: "anthropic"))
    #expect(reply.ranOn == "Your key, Claude")
    reply.apply(.answered(model: "apple.private-cloud-compute", provider: "apple-pcc"))
    #expect(reply.ranOn == "Private Cloud" && reply.continued().ranOn == "Private Cloud")
    #expect(Reply().ranOn == nil)
}

@Test func theAnsweredEventSurvivesTheWire() throws {
    let event = RickEvent.answered(model: "gemma", provider: "mlx-local")
    #expect(try JSONDecoder().decode(RickEvent.self, from: JSONEncoder().encode(event)) == event)
}
