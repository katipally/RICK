import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RHome
@testable import RModels

private func sentBody<M: LanguageModel>(_ reply: [String], _ make: (URLSession, String) -> M) async throws -> [String: Any] {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: reply) }
    _ = try await runCloud(cloudLoop(make(session, key), tools: []))
    return try #require(seen.requests.first).body
}

private func anthropicBody(_ model: String, dialect: AnthropicDialect = .anthropic, _ effort: Effort) async throws -> [String: Any] {
    try await sentBody(claudeText("ok")) { session, key in
        AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: model, dialect: dialect, effort: effort)
    }
}

private func chatBody(_ model: String, quirks: OpenAIQuirks = OpenAIQuirks(), _ effort: Effort) async throws -> [String: Any] {
    try await sentBody(openAIText("ok")) { session, key in
        OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: model, baseURL: URL(string: "https://llm.example.test/v1")!, quirks: quirks, effort: effort)
    }
}

private func geminiBody(_ model: String, _ effort: Effort) async throws -> [String: Any] {
    try await sentBody(geminiText("ok")) { session, key in GoogleModel(transport: CloudTransport(session: session) { key }, modelID: model, effort: effort) }
}

private func type(_ body: [String: Any]) -> String? { (body["thinking"] as? [String: Any])?["type"] as? String }
private func thinkingConfig(_ body: [String: Any]) -> [String: Any]? { (body["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any] }

@Test func defaultEffortAddsNothingToAnyWire() async throws {
    let claude = try await anthropicBody("claude-opus-5-5", .default)
    #expect(type(claude) == "adaptive" && claude["output_config"] == nil)
    let chat = try await chatBody("gpt-5.2", .default)
    #expect(chat["reasoning_effort"] == nil && chat["reasoning"] == nil)
    #expect(try await geminiBody("gemini-3-flash", .default)["generationConfig"].flatMap { ($0 as? [String: Any])?["thinkingConfig"] } == nil)
}

@Test func anthropicEffortUsesOutputConfigAndOffDisablesThinking() async throws {
    let high = try await anthropicBody("claude-opus-5-5", .high)
    #expect(type(high) == "adaptive" && (high["output_config"] as? [String: Any])?["effort"] as? String == "high")
    let off = try await anthropicBody("claude-opus-4-8", .off)
    #expect(type(off) == "disabled" && off["output_config"] == nil)
    #expect(type(try await anthropicBody("claude-sonnet-5-5", .off)) != "disabled", "Sonnet 5.5 refuses disabled")
}

@Test func miniMaxTakesOnlyOnOff() async throws {
    #expect(try await anthropicBody("MiniMax-M3", dialect: .minimax, .default)["thinking"] == nil)
    #expect(type(try await anthropicBody("MiniMax-M3", dialect: .minimax, .off)) == "disabled")
    let high = try await anthropicBody("MiniMax-M3", dialect: .minimax, .high)
    #expect(type(high) == "adaptive" && high["output_config"] == nil)
}

@Test func openAIAndOpenRouterEffortShapes() async throws {
    #expect(try await chatBody("gpt-5.2", .low)["reasoning_effort"] as? String == "low")
    #expect(try await chatBody("gpt-5.2", .off)["reasoning_effort"] as? String == "none")
    #expect(try await chatBody("gpt-5", .off)["reasoning_effort"] as? String == "minimal")
    let router = OpenAIQuirks(effortObject: true)
    #expect((try await chatBody("x/y", quirks: router, .medium)["reasoning"] as? [String: Any])?["effort"] as? String == "medium")
    #expect((try await chatBody("x/y", quirks: router, .off)["reasoning"] as? [String: Any])?["enabled"] as? Bool == false)
    #expect(try await chatBody("x/y", quirks: router, .high)["reasoning_effort"] == nil)
}

@Test func geminiUsesALevelOrABudgetByGeneration() async throws {
    #expect(thinkingConfig(try await geminiBody("gemini-3-flash", .high))?["thinkingLevel"] as? String == "high")
    #expect(thinkingConfig(try await geminiBody("gemini-3-flash", .off))?["thinkingLevel"] as? String == "minimal")
    #expect(thinkingConfig(try await geminiBody("gemini-2.5-flash", .off))?["thinkingBudget"] as? Int == 0)
    #expect(thinkingConfig(try await geminiBody("gemini-2.5-flash", .medium))?["thinkingBudget"] as? Int == 8_192)
}

@Test func aServerThatRefusesTheLevelIsAskedAgainWithoutItAndRemembersIt() async throws {
    let key = freshKey(), seen = Seen()
    let refusal = String(data: try JSONSerialization.data(withJSONObject: ["error": ["message": "Unknown parameter: reasoning_effort", "type": "invalid_request_error"]]), encoding: .utf8)!
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(status: 400, chunks: [refusal]) : StubCloud.Reply(chunks: openAIText("ok"))
    }
    let learned = LearnedQuirks()
    let model = OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: "local-model", baseURL: URL(string: "https://llm.example.test/v1")!, learned: learned, effort: .high)
    _ = try await runCloud(cloudLoop(model, tools: []))
    let sent = seen.requests.map(\.body)
    #expect(sent.count == 2 && sent[0]["reasoning_effort"] as? String == "high" && sent[1]["reasoning_effort"] == nil)
}

@Test func effortLevelsListOnlyWhatAModelTakes() {
    func levels(_ provider: String, _ id: String) -> [Effort] { Effort.levels(provider: provider, modelID: id) }
    #expect(levels("anthropic", "claude-opus-5-5") == [.default, .low, .medium, .high])
    #expect(levels("anthropic", "claude-sonnet-5-5") == Effort.allCases)
    #expect(levels("anthropic", "claude-haiku-4-5").isEmpty)
    #expect(levels("minimax", "MiniMax-M3") == [.default, .high] && levels("minimax", "MiniMax-M3.1-Flash").isEmpty && levels("minimax", "MiniMax-M2.5").isEmpty)
    #expect(levels("openai", "gpt-5.2") == Effort.allCases && levels("openai", "gpt-4o").isEmpty)
    #expect(levels("google", "gemini-2.5-pro") == [.default, .low, .medium, .high] && levels("google", "gemini-2.5-flash") == Effort.allCases)
    #expect(levels("google", "gemini-2.0-flash").isEmpty)
    #expect(levels("openrouter", "any/model") == Effort.allCases && levels("custom", "llama3") == Effort.allCases)
    #expect(levels("local", "apple").isEmpty && levels("nope", "x").isEmpty)
}

@Test func defaultMeansTheQuickestLevelEachModelTakesOnEveryProvider() {
    func sent(_ provider: CloudProvider, _ id: String, stored: String? = nil) -> Effort {
        var r = ModelRouter(selection: .cloud(provider, id: id), consent: ConsentLedger([provider]), hasKey: { _ in true })
        r.efforts = stored.map { [provider.rawValue: $0] } ?? [:]
        return r.effort(provider)
    }
    #expect(sent(.anthropic, "claude-haiku-5-5") == .off && sent(.anthropic, "claude-sonnet-5-5") == .off, "Sonnet 5.5 maps off to between_tools")
    #expect(sent(.anthropic, "claude-opus-5-5") == .low && sent(.anthropic, "claude-fable-5-1") == .low, "models that always think get the lowest effort")
    #expect(sent(.anthropic, "claude-haiku-4-5") == .default)
    #expect(sent(.minimax, "MiniMax-M3") == .default && sent(.minimax, "MiniMax-M2.7") == .default, "M3 is off when thinking is omitted")
    #expect(sent(.openai, "gpt-5.6-sol") == .off && sent(.openai, "o4-mini") == .low && sent(.openai, "gpt-6-sol") == .default)
    #expect(sent(.google, "gemini-3.6-flash") == .off && sent(.google, "gemini-2.5-flash") == .off)
    #expect(sent(.google, "gemini-4-argon") == .low && sent(.google, "gemini-2.5-pro") == .low)
    #expect(sent(.openrouter, "any/model") == .off && sent(.custom, "llama3") == .off)
#if false
    for provider in CloudProvider.allCases where provider != .custom { #expect(sent(provider, provider.defaultModel) == Effort.quickest(of: Effort.levels(provider: provider.rawValue, modelID: provider.defaultModel))) }
#endif
    #expect(sent(.openai, "gpt-5.6-terra") == .off && sent(.google, "gemini-3.8-flash") == .off && sent(.minimax, "MiniMax-M3.1-Flash") == .default, "the mid-tier defaults think as little as they can")
    #expect(sent(.anthropic, "claude-opus-5-5", stored: "high") == .high && sent(.google, "gemini-4-argon", stored: "medium") == .medium, "a higher level stays selectable")
    #expect(sent(.minimax, "MiniMax-M3", stored: "high") == .high && sent(.openai, "gpt-5.6-sol", stored: "default") == .off)
    #expect(sent(.minimax, "MiniMax-M3", stored: "off") == .default, "a level the model no longer lists falls back")
}

@Test func theQuickestLevelReachesEachWireInItsOwnShape() async throws {
    #expect(type(try await anthropicBody("claude-haiku-5-5", .off)) == "disabled")
    let always = try await anthropicBody("claude-fable-5-1", .low)
    #expect(type(always) == "adaptive" && (always["output_config"] as? [String: Any])?["effort"] as? String == "low")
    #expect(try await chatBody("gpt-5.6-sol", .off)["reasoning_effort"] as? String == "none")
    #expect(try await chatBody("o4-mini", .low)["reasoning_effort"] as? String == "low")
    #expect(thinkingConfig(try await geminiBody("gemini-4-argon", .low))?["thinkingLevel"] as? String == "low")
    #expect(thinkingConfig(try await geminiBody("gemini-2.5-pro", .low))?["thinkingBudget"] as? Int == 1_024)
}

@Test func aQuickestLevelTheServerRefusesIsDroppedAndRememberedLikeAnyOther() async throws {
    let key = freshKey(), seen = Seen()
    let refusal = String(data: try JSONSerialization.data(withJSONObject: ["error": ["message": "Reasoning is mandatory for this endpoint and cannot be disabled", "type": "invalid_request_error"]]), encoding: .utf8)!
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["reasoning"]) != nil ? StubCloud.Reply(status: 400, chunks: [refusal]) : StubCloud.Reply(chunks: openAIText("ok"))
    }
    let model = OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: "vendor/thinker", baseURL: URL(string: "https://llm.example.test/v1")!, quirks: OpenAIQuirks(effortObject: true), learned: LearnedQuirks(), effort: .off)
    _ = try await runCloud(cloudLoop(model, tools: []))
    #expect(seen.requests.map { $0.body["reasoning"] != nil } == [true, false])
}

@Test func quickestPicksOffThenLowThenNothing() {
    #expect(Effort.quickest(of: [.default, .off, .low]) == .off)
    #expect(Effort.quickest(of: [.default, .low]) == .low)
    #expect(Effort.quickest(of: [.default, .high]) == .default)
    #expect(Effort.quickest(of: []) == .default)
}

@Test func geminiThatRefusesThinkingIsAskedAgainWithoutItAndRemembersTheRefusal() async throws {
    let key = freshKey("AIzaTest"), seen = Seen(), learned = LearnedQuirks()
    let refusal = String(data: try JSONSerialization.data(withJSONObject: ["error": ["code": 400, "message": "Unable to submit request because thinkingConfig is not supported by this model."]]), encoding: .utf8)!
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        let config = ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["generationConfig"] as? [String: Any])?["thinkingConfig"]
        return config != nil ? StubCloud.Reply(status: 400, chunks: [refusal]) : StubCloud.Reply(chunks: geminiText("ok"))
    }
    let model = GoogleModel(transport: CloudTransport(session: session) { key }, modelID: "gemini-4-argon", effort: .low, learned: learned)
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(model, tools: [], emitted))
    #expect(seen.requests.map { thinkingConfig($0.body) != nil } == [true, false] && emitted.texts.last == "ok")
    #expect(learned.quirks(CloudProvider.google.defaultBaseURL!, "gemini-4-argon", default: OpenAIQuirks()).refusedEfforts == [.low])
    _ = try await runCloud(cloudLoop(model, tools: []))
    #expect(seen.count == 3 && thinkingConfig(seen.requests[2].body) == nil, "later rounds do not pay for the same 400")
}

private func toolModel(_ session: URLSession, _ key: String, _ id: String) -> OpenAIChatModel {
    OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: id, baseURL: URL(string: "https://api.openai.com/v1")!, quirks: .openAI)
}

@Test func gpt6TakesToolsOnChatCompletionsOnlyWithEffortNone() async throws {
    #expect(Effort.levels(provider: "openai", modelID: "gpt-6-sol").isEmpty && Effort.levels(provider: "openai", modelID: "gpt-6-luna").isEmpty)
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: openAIText("ok")) }
    for model in ["gpt-6-sol", "gpt-5.2"] {
        _ = try await runCloud(cloudLoop(toolModel(session, key, model), tools: [CloudProbe()]))
    }
    let sent = seen.requests.map(\.body)
    #expect(sent[0]["reasoning_effort"] as? String == "none" && sent[1]["reasoning_effort"] == nil)
}

@Test func aModelOnlyTheResponsesAPIServesRoutesThereAndIsListedWhileProModelsAreNot() async throws {
    #expect(["gpt-5-pro", "gpt-5.5-pro", "o3-pro-2025-06-10"].allSatisfy { CloudModelList.isPro($0) })
    #expect(!["gpt-6-sol", "gpt-6-luna", "gpt-5.6-sol", "gpt-4o", "gpt-6.1-sol", "gpt-6-astra"].contains { CloudModelList.isPro($0) })
    #expect(["gpt-6.1-sol", "gpt-6-astra"].allSatisfy { ModelCatalog.traits(.openai, $0).responsesOnlyWithTools } && !ModelCatalog.traits(.openai, "gpt-6-sol").responsesOnlyWithTools)
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: responsesText("ok")) }
    _ = try await runCloud(cloudLoop(responsesModel(session, key: key), tools: [CloudProbe()]))
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "https://api.openai.com/v1/responses" && first.body["input"] != nil && first.body["messages"] == nil)
}

@Test func aRefusedLevelIsDroppedOnlyForThatLevel() async throws {
    let key = freshKey(), seen = Seen(), learned = LearnedQuirks()
    let refusal = String(data: try JSONSerialization.data(withJSONObject: ["error": ["message": "Invalid value for reasoning_effort: 'high'", "type": "invalid_request_error"]]), encoding: .utf8)!
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["reasoning_effort"] as? String) == "high" ? StubCloud.Reply(status: 400, chunks: [refusal]) : StubCloud.Reply(chunks: openAIText("ok"))
    }
    for effort in [Effort.high, .high, .low] {
        let model = OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: "m", baseURL: URL(string: "https://llm.example.test/v1")!, learned: learned, effort: effort)
        _ = try await runCloud(cloudLoop(model, tools: []))
    }
    #expect(seen.requests.map { $0.body["reasoning_effort"] as? String } == ["high", nil, nil, "low"])
}

@Test func settingsHoldNoModelByDefaultAndKeepWhatTheyAreGiven() throws {
    let fresh = try RickSettings.decode(Data("{}".utf8))
    #expect(fresh.model == nil && fresh.reasoningEffort.isEmpty && fresh.imageOutput == "off" && fresh.imageOutputModels.isEmpty)
    var settings = RickSettings()
    settings.model = "anthropic:claude-haiku-5-5"
    settings.reasoningEffort = ["anthropic": "high"]
    settings.imageOutput = "openai"; settings.imageOutputModels = ["openai": "gpt-image-2"]
    let data = try settings.encoded()
    let text = String(decoding: data, as: UTF8.self)
    for key in ["model", "reasoning_effort", "image_output", "image_output_models"] { #expect(text.contains("\"\(key)\"")) }
    for key in ["model_chain", "aux_models", "crew_models", "cloud_models", "fallback_to_local", "image_route", "helper_model"] { #expect(!text.contains(key)) }
    #expect(try RickSettings.decode(data) == settings)
}

@Test func theOneHourCacheIsForLargeConversationsNobodyIsWaitingOn() async throws {
    func ttl(machinePaced: Bool) async throws -> CacheTTL? {
        var router = ModelRouter(selection: .cloud(.anthropic, id: "claude-sonnet-5-5"), consent: ConsentLedger([.anthropic]), hasKey: { _ in true })
        router.online = { false }; router.machinePaced = machinePaced
        return (try await router.backend(local: DeferredBackend(localBackend())).model as? RecordedModel<AnthropicModel>)?.base.ttl
    }
    #expect(try await ttl(machinePaced: false) == .hour)
    #expect(try await ttl(machinePaced: true) == .fiveMinutes)
}
