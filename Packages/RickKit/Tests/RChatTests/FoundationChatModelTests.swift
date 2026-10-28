import Foundation
import FoundationModels
import Testing
@testable import RChat

/// A scripted `LanguageModel`, so the generalized chat model runs without any real weights.
struct ScriptedLanguageModel: LanguageModel {
    enum Step: Hashable, Sendable { case reason(String), say(String) }
    var script: [Step]
    /// Requests whose transcript holds more entries than this fail with a context overflow.
    var entryLimit = Int.max
    var capabilities = LanguageModelCapabilities([.reasoning])
    var executorConfiguration: Executor.Configuration { .init(script: script, entryLimit: entryLimit) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var script: [Step]; var entryLimit: Int }
        typealias Model = ScriptedLanguageModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }
        func respond(to request: LanguageModelExecutorGenerationRequest, model: ScriptedLanguageModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            if request.transcript.count > configuration.entryLimit {
                throw LanguageModelError.contextSizeExceeded(.init(contextSize: 100, tokenCount: 200, debugDescription: "test overflow"))
            }
            let reasoningID = UUID().uuidString, responseID = UUID().uuidString
            for step in configuration.script {
                switch step {
                case .reason(let text): await channel.send(.reasoning(entryID: reasoningID, action: .appendText(text, tokenCount: 1)))
                case .say(let text): await channel.send(.response(entryID: responseID, action: .appendText(text, tokenCount: 1)))
                }
            }
        }
    }
}

private func backend(_ model: ScriptedLanguageModel, contextSize: Int = 4096) -> LocalBackend {
    LocalBackend(model: model, contextSize: contextSize) { entries, _ in entries.count * 10 }
}

private func collect(_ model: some ChatModel, _ request: ModelRequest) async throws -> [ModelStreamEvent] {
    var events: [ModelStreamEvent] = []
    for try await event in model.stream(request) { events.append(event) }
    return events
}

@Test func reasoningStreamsApartFromTheAnswer() async throws {
    let model = FoundationChatModel(backend: backend(.init(script: [.reason("Let me "), .reason("think."), .say("Four.")])))
    let events = try await collect(model, ModelRequest(messages: [.user("2+2?")]))
    var thinking = "", text = ""
    for case .thinkingSnapshot(let snapshot) in events { thinking = snapshot }
    for case .textSnapshot(let snapshot) in events { text = snapshot }
    #expect(thinking == "Let me think.")
    #expect(text == "Four.")
    #expect(events.last == .stop(.endTurn))
}

@Test func modelsWithoutReasoningEmitNoThinking() async throws {
    var scripted = ScriptedLanguageModel(script: [.say("Hi")])
    scripted.capabilities = LanguageModelCapabilities([])
    let events = try await collect(FoundationChatModel(backend: backend(scripted)), ModelRequest(messages: [.user("Hi")]))
    #expect(!events.contains { if case .thinkingSnapshot = $0 { true } else { false } })
}

@Test func overflowBeforeAnyOutputTrimsOldestTurnAndRetries() async throws {
    var scripted = ScriptedLanguageModel(script: [.say("ok")], entryLimit: 2)
    scripted.capabilities = LanguageModelCapabilities([.toolCalling])
    let request = ModelRequest(messages: [.user("one"), .assistant("a1"), .user("two"), .assistant("a2"), .user("three")])
    let events = try await collect(FoundationChatModel(backend: backend(scripted), tools: [OverflowProbeTool()]), request)
    #expect(events.contains(.contextTrimmed))
    #expect(events.contains(.textSnapshot("ok")))
}

@Test func overflowWithNothingLeftToTrimFails() async {
    let scripted = ScriptedLanguageModel(script: [.say("ok")], entryLimit: 0)
    await #expect(throws: ChatError.contextTooLarge) {
        _ = try await collect(FoundationChatModel(backend: backend(scripted)), ModelRequest(messages: [.user("only")]))
    }
}

@Test func oversizedHistoryIsTrimmedBeforeGeneration() async throws {
    let request = ModelRequest(messages: [.user("one"), .assistant("a1"), .user("two"), .assistant("a2"), .user("three")], maxTokens: 128)
    // 10 tokens per entry, a 128 token reply and a 64 token reserve: five entries overflow 230, three fit.
    let tight = backend(.init(script: [.say("ok")]), contextSize: 230)
    let events = try await collect(FoundationChatModel(backend: tight), request)
    #expect(events.contains(.contextTrimmed))
}

@Test func unavailableBackendReportsWhy() async {
    var unavailable = backend(.init(script: [.say("x")]))
    unavailable.unavailableReason = "Turn it on."
    await #expect(throws: ChatError.unavailable("Turn it on.")) {
        _ = try await collect(FoundationChatModel(backend: unavailable), ModelRequest(messages: [.user("Hi")]))
    }
}

@Test func imagesNeedVisionCapability() async {
    let image = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=")
    await #expect(throws: ChatError.imagesUnavailable) {
        _ = try await collect(FoundationChatModel(backend: backend(.init(script: [.say("x")]))), ModelRequest(messages: [.user("Look", images: [image])]))
    }
}

@Generable private struct OverflowArguments { var query: String }
private struct OverflowProbeTool: Tool {
    let description = "Unused; present only so the request carries tools."
    var name: String { "overflow_probe" }
    func call(arguments: OverflowArguments) async throws -> String { "" }
}

@Test func replyReasoningSurvivesPersistence() {
    var reply = Reply()
    reply.apply(thinking: "step one")
    reply.apply(snapshot: "Answer")
    reply.finish(.complete)
    #expect(reply.blocks == [.thinking("step one", signature: nil), .text("Answer")])
    #expect(Reply(blocks: reply.blocks, end: .complete).thinking == "step one")
}

@Test func engineDeliversLatestReasoning() async {
    let model = ScriptedModel(events: [.thinkingSnapshot("a"), .thinkingSnapshot("ab"), .textSnapshot("Done"), .stop(.endTurn)])
    var thinking = ""
    for await event in ChatEngine(model: model).run(ModelRequest(messages: [.user("Hi")])) {
        if case .thinkingSnapshot(let text) = event { thinking = text }
    }
    #expect(thinking == "ab")
}
