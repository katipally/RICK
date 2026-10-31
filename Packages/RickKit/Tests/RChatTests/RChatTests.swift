import Foundation
import FoundationModels
import os
import Testing
@testable import RChat

struct ScriptedModel: ChatModel {
    var events: [ModelStreamEvent]
    var fails = false
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            if fails { continuation.finish(throwing: ChatError.invalidRequest("Test failure")) }
            else { continuation.finish() }
        }
    }
}

@Test func snapshotsReplaceRatherThanDuplicateText() async {
    let model = ScriptedModel(events: [.textSnapshot("Hel"), .textSnapshot("Hello"), .textSnapshot("Hello!"), .stop(.endTurn)])
    var reply = Reply()
    var completed = false
    for await event in ChatEngine(model: model).run(ModelRequest(messages: [.user("Hi")])) {
        if case .textSnapshot(let text) = event { reply.apply(snapshot: text) }
        if case .completed = event { completed = true }
    }
    #expect(reply.text == "Hello!")
    #expect(completed)
}

@Test func snapshotCorrectionsArePreserved() async {
    let model = ScriptedModel(events: [.textSnapshot("A wrong word"), .textSnapshot("A corrected word"), .stop(.endTurn)])
    var reply = Reply()
    for await event in ChatEngine(model: model).run(ModelRequest(messages: [.user("Hi")])) {
        if case .textSnapshot(let text) = event { reply.apply(snapshot: text) }
    }
    #expect(reply.text == "A corrected word")
}

@Test func unfinishedStreamReportsFailure() async {
    var failed = false
    for await event in ChatEngine(model: ScriptedModel(events: [.textSnapshot("partial")])).run(ModelRequest(messages: [.user("Hi")])) {
        if case .failed = event { failed = true }
    }
    #expect(failed)
}

@Test func generationErrorsReachTheUI() async {
    var error: String?
    for await event in ChatEngine(model: ScriptedModel(events: [], fails: true)).run(ModelRequest(messages: [.user("Hi")])) {
        if case .failed(let message) = event { error = message }
    }
    #expect(error == "Test failure")
}

@Test func contextNoticeReachesTheUI() async {
    var notice = false
    for await event in ChatEngine(model: ScriptedModel(events: [.contextTrimmed, .textSnapshot("Answer"), .stop(.maxTokens)])).run(ModelRequest(messages: [.user("Hi")])) {
        if case .contextTrimmed = event { notice = true }
    }
    #expect(notice)
}

@Test func transcriptPreservesRolesAndExcludesOldReasoning() throws {
    let request = ModelRequest(system: "You are Rick", messages: [
        .user("First question"),
        NeutralMessage(role: .assistant, content: [.thinking("old reasoning", signature: nil), .text("First answer")]),
        .user("Next question")
    ])
    let prepared = try LocalTranscript.prepare(request)
    #expect(prepared.instructions.count == 1)
    #expect(prepared.history.count == 2)
    guard case .instructions(let instruction) = prepared.instructions[0],
          case .prompt(let question) = prepared.history[0],
          case .response(let answer) = prepared.history[1] else { Issue.record("Incorrect transcript roles"); return }
    #expect(instruction.segments.count == 1)
    #expect(question.segments.count == 1)
    #expect(answer.segments.count == 1)
}

@Test func historyTrimmingRemovesCompleteOldestTurn() throws {
    let prepared = try LocalTranscript.prepare(ModelRequest(messages: [.user("one"), .assistant("answer one"), .user("two"), .assistant("answer two"), .user("latest")]))
    let suffix = LocalTranscript.droppingOldestTurn(prepared.history)
    #expect(suffix.count == 2)
    guard case .prompt(let prompt) = suffix[0], case .text(let text) = prompt.segments[0] else { Issue.record("History must begin with a user prompt"); return }
    #expect(text.content == "two")
    #expect(LocalTranscript.droppingOldestTurn(suffix).isEmpty)
    #expect(LocalTranscript.droppingOldestTurn([]).isEmpty)
}

@Test func malformedLatestTurnIsRejected() {
    #expect(throws: ChatError.self) { try LocalTranscript.prepare(ModelRequest(messages: [])) }
    #expect(throws: ChatError.self) { try LocalTranscript.prepare(ModelRequest(messages: [.assistant("wrong role")])) }
    #expect(throws: ChatError.self) { try LocalTranscript.prompt(for: [.thinking("not a prompt", signature: nil)]) }
}

@Test func imageAttachmentBecomesNativeMultimodalContent() throws {
    let image = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=")
    let content: [RChat.ContentBlock] = [.text("Describe this"), .image(image)]
    let segments = try LocalTranscript.segments(for: content)
    #expect(segments.count == 2)
    guard case .attachment(let attachment) = segments[1], case .image(let nativeImage) = attachment.content else { Issue.record("Expected a native image attachment"); return }
    #expect(nativeImage.cgImage.width == 1)
    _ = try LocalTranscript.prompt(for: content)
}

@Test func invalidImagesAreNotSilentlyDropped() {
    #expect(throws: ChatError.invalidImage) {
        try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: "invalid"))
    }
}

@Test func replyBudgetFitsLocalContext() {
    #expect(FoundationChatModel.replyBudget(requested: 16384, contextSize: 4096) == 2048)
    #expect(FoundationChatModel.replyBudget(requested: 512, contextSize: 4096) == 512)
    #expect(FoundationChatModel.replyBudget(requested: -1, contextSize: 4096) == 128)
    #expect(FoundationChatModel.replyBudget(requested: Int.max, contextSize: 4096, reasoning: true) == 2048)
    #expect(FoundationChatModel.replyBudget(requested: 512, contextSize: 16_384, reasoning: true) == 2560)
}

@Test func unavailableStatesHaveActionableExplanations() {
    for status in [LocalModelStatus.deviceNotEligible, .appleIntelligenceNotEnabled, .modelNotReady, .unavailable] {
        #expect(!status.isAvailable)
        #expect(!status.title.isEmpty)
        #expect(!status.detail.isEmpty)
    }
    #expect(LocalModelStatus.available.isAvailable)
}

func checkAppleLocalGeneration() async throws {
    #expect(AppleSystemModel.status.isAvailable)
    var text = ""
    for try await event in FoundationChatModel().stream(ModelRequest(system: "Answer briefly.", messages: [.user("What is two plus two?")], maxTokens: 128)) {
        if case .textSnapshot(let snapshot) = event { text = snapshot }
    }
    #expect(!text.isEmpty)
}

actor CancellationProbe {
    private(set) var cancelled = false
    func markCancelled() { cancelled = true }
}
struct WaitingModel: ChatModel {
    let started: AsyncStream<Void>.Continuation
    let probe: CancellationProbe
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.textSnapshot("partial"))
                    started.yield(())
                    try await Task.sleep(for: .seconds(30))
                    continuation.yield(.stop(.endTurn))
                    continuation.finish()
                } catch {
                    await probe.markCancelled()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
@Test func stoppingConsumerCancelsLocalGeneration() async {
    let (started, continuation) = AsyncStream<Void>.makeStream()
    let probe = CancellationProbe()
    let model = WaitingModel(started: continuation, probe: probe)
    let reader = Task {
        for await _ in ChatEngine(model: model).run(ModelRequest(messages: [.user("Hi")])) {}
    }
    for await _ in started { break }
    reader.cancel()
    await reader.value
    for _ in 0..<100 {
        if await probe.cancelled { break }
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(await probe.cancelled)
}

/// Its stream ends as soon as the consumer cancels, but the work behind it keeps going for `duration`.
struct LingeringModel: ChatModel {
    let started: AsyncStream<Void>.Continuation
    let unwound: OSAllocatedUnfairLock<Bool>
    let duration: Duration
    private let work = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    init(started: AsyncStream<Void>.Continuation, unwound: OSAllocatedUnfairLock<Bool>, duration: Duration) {
        self.started = started; self.unwound = unwound; self.duration = duration
    }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.textSnapshot("partial"))
                started.yield(())
                try? await Task.sleep(for: .seconds(30))
                await Task { try? await Task.sleep(for: duration) }.value
                unwound.withLock { $0 = true }
                continuation.finish()
            }
            work.withLock { $0 = task }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func finished() async { await work.withLock { $0 }?.value }
}

private func runUntilStarted(_ engine: ChatEngine, _ started: AsyncStream<Void>) async {
    let reader = Task { for await _ in engine.run(ModelRequest(messages: [.user("Hi")])) {} }
    for await _ in started { break }
    reader.cancel()
    await reader.value
}

@Test(.timeLimit(.minutes(1))) func stopWaitsForTheModelWorkToUnwind() async {
    let (started, continuation) = AsyncStream<Void>.makeStream()
    let unwound = OSAllocatedUnfairLock(initialState: false)
    let engine = ChatEngine(model: LingeringModel(started: continuation, unwound: unwound, duration: .milliseconds(300)))
    await runUntilStarted(engine, started)
    #expect(unwound.withLock { $0 } == false)
    #expect(await engine.stop(timeout: .seconds(10)))
    #expect(unwound.withLock { $0 })
}

@Test(.timeLimit(.minutes(1))) func stopGivesUpOnWorkThatNeverUnwinds() async {
    let (started, continuation) = AsyncStream<Void>.makeStream()
    let unwound = OSAllocatedUnfairLock(initialState: false)
    let engine = ChatEngine(model: LingeringModel(started: continuation, unwound: unwound, duration: .seconds(3)))
    await runUntilStarted(engine, started)
    let begin = ContinuousClock.now
    #expect(await engine.stop(timeout: .milliseconds(150)) == false)
    #expect(ContinuousClock.now - begin < .seconds(2))
}

@Test(.timeLimit(.minutes(1))) func stopReportsSuccessWhenTheWorkUnwindsInTime() async {
    for _ in 0..<50 {
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let unwound = OSAllocatedUnfairLock(initialState: false)
        let engine = ChatEngine(model: LingeringModel(started: continuation, unwound: unwound, duration: .zero))
        await runUntilStarted(engine, started)
        #expect(await engine.stop(timeout: .seconds(10)))
    }
}
