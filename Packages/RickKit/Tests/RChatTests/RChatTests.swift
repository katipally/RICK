import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import os
import UniformTypeIdentifiers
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
        if case .turnEnded = event { completed = true }
    }
    #expect(reply.text == "Hello!")
    #expect(completed)
}

@Test func theTurnOutcomeReachesTheEventStreamWithItsReason() async {
    let model = ScriptedModel(events: [.textSnapshot("No."), .outcome(.couldNot("no access")), .turnStats(rounds: 1, limit: nil), .stop(.endTurn)])
    var outcomes: [RickEvent] = []
    for await event in ChatEngine(model: model).run(ModelRequest(messages: [.user("Hi")])) {
        if case .outcome = event { outcomes.append(event) }
    }
    #expect(outcomes == [.outcome(kind: .couldNot, detail: "no access")])
    #expect(String(decoding: try! EventEnvelope.encoder.encode(outcomes[0]), as: UTF8.self) == #"{"outcome":{"detail":"no access","kind":"could_not"}}"#)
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
        if case .notice = event { notice = true }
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

private func pngBase64(width: Int, height: Int, seed: Int = 0) -> String {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for band in 0..<16 {
        context.setFillColor(CGColor(red: CGFloat((band + seed) % 7) / 7, green: CGFloat(band) / 16, blue: CGFloat(seed % 5) / 5, alpha: 1))
        context.fill(CGRect(x: 0, y: height * band / 16, width: width, height: height / 16 + 1))
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return (data as Data).base64EncodedString()
}

@Test func storedImageDecodesOnceAndIsServedFromTheCacheByName() throws {
    let name = UUID().uuidString + ".png"
    let first = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: pngBase64(width: 64, height: 32), file: name))
    // A hit never reads the payload: its name already identifies the pixels.
    let second = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: "not decoded", file: name))
    #expect(first === second)
    let other = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: pngBase64(width: 64, height: 32), file: UUID().uuidString + ".png"))
    #expect(other !== first)
}

@Test func inlineImagesShareACacheEntryOnlyWhenTheirPayloadsMatch() throws {
    let payload = pngBase64(width: 40, height: 40, seed: 1)
    let otherPayload = pngBase64(width: 40, height: 40, seed: 2)
    #expect(payload != otherPayload)
    let first = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: payload))
    #expect(try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: payload)) === first)
    let different = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: otherPayload))
    #expect(different !== first)
}

@Test func failedDecodesAreNeverCached() throws {
    let name = UUID().uuidString + ".png"
    #expect(throws: ChatError.invalidImage) { try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: "invalid", file: name)) }
    let image = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: pngBase64(width: 8, height: 8), file: name))
    #expect(image.width == 8)
}

@Test func conversationsWithoutImagesNeedNoDecoding() throws {
    #expect(try LocalTranscript.segments(for: []).isEmpty)
    let prepared = try LocalTranscript.prepare(ModelRequest(messages: [.user("one"), .assistant("two"), .user("three")]))
    #expect(prepared.history.count == 2)
}

@Test func manyLargeHistoryImagesDecodeOnlyOnTheFirstTurn() throws {
    let run = UUID().uuidString
    let images = (0..<4).map { ImageSource(mediaType: "image/png", base64Data: pngBase64(width: 3000, height: 2400, seed: $0), file: "\(run)-\($0).png") }
    var messages = images.map { NeutralMessage(role: .user, content: [.image($0)]) }
    messages.insert(contentsOf: [NeutralMessage.user("history"), .assistant("ok")], at: 0)
    messages.append(.user("latest"))
    let clock = ContinuousClock()
    var cold: LocalTranscript?
    let first = try clock.measure { cold = try LocalTranscript.prepare(ModelRequest(messages: messages)) }
    var warm: LocalTranscript?
    // The payloads are unreadable on the second turn; only the cache can supply the pixels.
    let replay = messages.map { message in
        NeutralMessage(role: message.role, content: message.content.map { block in
            if case .image(var source) = block { source.base64Data = ""; return .image(source) }
            return block
        })
    }
    let second: Duration
    do { second = try clock.measure { warm = try LocalTranscript.prepare(ModelRequest(messages: replay)) } }
    catch ChatError.invalidImage { try Test.cancel("The system purged the decoded-image cache under memory pressure, so no pixels are left to reuse") }
    print("4 images, 3000x2400: first turn \(first), second turn \(second)")
    let decoded = try #require(cold), reused = try #require(warm)
    #expect(decoded.history.count == reused.history.count)
    #expect(second < first)
    for entry in reused.history {
        guard case .prompt(let prompt) = entry, case .attachment(let attachment) = prompt.segments.last,
              case .image(let image) = attachment.content else { continue }
        #expect(max(image.cgImage.width, image.cgImage.height) <= LocalTranscript.maximumImageDimension)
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
    for try await event in FoundationChatModel(backend: .apple).stream(ModelRequest(system: "Answer briefly.", messages: [.user("What is two plus two?")], maxTokens: 128)) {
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

@Test func onlyInteractiveSourcesSearchPastChatsAndOutsideCallersNeverSeeTheTool() {
    #expect(TurnSource.allCases.filter(\.searchesChats) == [.notch, .voice, .cli])
    #expect(TurnSource.hiddenFromExternal.contains("chat_search"))
}
