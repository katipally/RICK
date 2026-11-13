import Foundation
import FoundationModels
import Testing
@testable import RChat
import RHome
@testable import RModels

private func makeRouter(_ provider: CloudProvider, session: URLSession = .shared, key: String? = nil, consent: Bool = true, online: Bool = true, entered: String? = nil, model: String? = nil, catalog: CloudModelList = CloudModelList()) throws -> (ModelRouter, Keychain) {
    let keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
    if let key { try keychain.save(key, for: provider.rawValue) }
    var router = ModelRouter(chain: [ChainEntry(route: .cloud(provider)), ChainEntry(route: .local)], consent: ConsentLedger(consent ? [provider] : []), health: RouteHealth(),
                             models: model.map { [provider.rawValue: $0] } ?? [:], baseURLs: entered.map { [provider.rawValue: $0] } ?? [:], keychain: keychain, session: session)
    router.online = { online }; router.pccReady = { false }; router.catalog = catalog
    return (router, keychain)
}

private func plan(_ router: ModelRouter) -> ModelRouter.Plan { router.plan(.init(tokens: 200, images: false), localWindow: 8_192, localSeesImages: false) }

private func send(through router: ModelRouter, _ provider: CloudProvider) async throws {
    let backend = try await router.backend(.cloud(provider), local: localBackend(), box: FailureBox())
    var budget = TurnBudget(); budget.rounds = 1
    _ = try await runCloud(TurnLoop(model: backend.model, tools: [], options: GenerationOptions(), reasons: false, budget: budget, pause: { _ in }) { _ in })
}

private func json(_ object: Any) -> StubCloud.Reply { StubCloud.Reply(chunks: [String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!]) }

private func stubKey() -> String { "stub-" + UUID().uuidString }

// MARK: Providers and settings

@Test func everyProviderHasAWireAnAddressAndAKeyRule() {
    #expect(CloudProvider.allCases.map(\.rawValue) == ["anthropic", "google", "openai", "minimax", "openrouter", "custom"])
    #expect(CloudProvider.allCases.filter { $0.wire == .openAIChat } == [.openai, .openrouter, .custom] && CloudProvider.minimax.wire == .anthropic)
    #expect(CloudProvider.allCases.filter { $0.defaultBaseURL == nil } == [.custom] && CloudProvider.allCases.filter { !$0.keyRequired } == [.custom])
    for provider in CloudProvider.allCases where provider != .custom { #expect(!provider.models.isEmpty && provider.models.contains(provider.defaultModel) && provider.host == provider.defaultBaseURL?.host()) }
    #expect(CloudProvider.custom.models.isEmpty && CloudProvider.custom.defaultModel == "")
}

@Test func eachProviderStartsOnItsMidTierModelAndKeepsTheTopOnesSelectable() {
    #expect(CloudProvider.allCases.filter { $0 != .custom }.map(\.defaultModel) == ["claude-sonnet-5-5", "gemini-3.8-flash", "gpt-5.6-terra", "MiniMax-M3.1-Flash", "anthropic/claude-sonnet-5.5"])
    for provider in CloudProvider.allCases where provider != .custom { #expect(provider.defaultModel != provider.models.first || provider == .openrouter, "\(provider) does not open on its flagship") }
    #expect(["claude-fable-5-1", "gemini-4-argon", "gpt-5.6-sol", "MiniMax-M3"].allSatisfy { top in CloudProvider.allCases.contains { $0.models.contains(top) } })
}

@Test func aModelThePersonPickedIsKeptAndOnlyAnUnsetProviderTakesTheNewDefault() {
    let router = ModelRouter(chain: [ChainEntry(route: .cloud(.anthropic)), ChainEntry(route: .local)], consent: ConsentLedger([.anthropic]), health: RouteHealth(), models: ["anthropic": "claude-fable-5-1"], hasKey: { _ in true })
    #expect(router.modelID(.anthropic) == "claude-fable-5-1" && router.modelID(.openai) == "gpt-5.6-terra")
    #expect(try! RickSettings.decode(Data(#"{"cloud_models":{"openai":"gpt-5.6-sol"}}"#.utf8)).cloudModels["openai"] == "gpt-5.6-sol")
}

@Test func aCustomAddressMustBeHTTPOrHTTPSWithAHostAndNoLogin() {
    let custom = CloudProvider.custom
    #expect(custom.baseURL(entered: " http://localhost:11434/v1 ")?.absoluteString == "http://localhost:11434/v1")
    for bad in [nil, "", "localhost:11434", "ftp://x.test/v1", "http://", "https://user:pw@x.test/v1", "not a url"] { #expect(custom.baseURL(entered: bad) == nil, "\(bad ?? "nil")") }
    #expect(CloudProvider.openai.baseURL(entered: "http://evil.test") == CloudProvider.openai.defaultBaseURL)
}

@Test func plainHTTPIsAllowedOnlyOnThisMacOrItsOwnNetwork() {
    let custom = CloudProvider.custom
    for onNetwork in ["http://localhost:11434/v1", "http://LOCALHOST/v1", "http://127.0.0.1:1234/v1", "http://127.9.9.9/v1", "http://[::1]:8080/v1", "http://studio.local:11434/v1", "http://10.0.0.5/v1",
                      "http://172.16.0.1/v1", "http://172.31.255.1/v1", "http://192.168.1.20:1234/v1", "http://169.254.3.4/v1", "http://[fd12:3456::1]/v1", "http://[fe80::1]/v1"] {
        #expect(custom.baseURL(entered: onNetwork) != nil && custom.addressProblem(entered: onNetwork) == nil, "\(onNetwork)")
    }
    for outside in ["http://example.com/v1", "http://8.8.8.8/v1", "http://172.32.0.1/v1", "http://172.15.0.1/v1", "http://192.169.1.1/v1", "http://11.0.0.1/v1", "http://localhost.evil.com/v1",
                    "http://127.1/v1", "http://[2001:db8::1]/v1", "http://[::ffff:8.8.8.8]/v1", "http://mybox/v1"] {
        #expect(custom.baseURL(entered: outside) == nil && custom.addressProblem(entered: outside) == "Use https for servers outside your network.", "\(outside)")
    }
    #expect(custom.baseURL(entered: "https://example.com/v1") != nil && custom.baseURL(entered: "HTTPS://10.0.0.5/v1") != nil)
}

@Test func anAddressProblemIsReportedOnlyForACustomServerThatHasAnEntry() {
    let custom = CloudProvider.custom
    #expect(custom.addressProblem(entered: nil) == nil && custom.addressProblem(entered: "  ") == nil && custom.addressProblem(entered: "http://localhost/v1") == nil)
    for malformed in ["localhost:11434", "ftp://x.test/v1", "http://", "https://user:pw@x.test/v1", "not a url"] { #expect(custom.addressProblem(entered: malformed)?.hasPrefix("Enter a full address") == true, "\(malformed)") }
    #expect(CloudProvider.openai.addressProblem(entered: "http://evil.test") == nil)
}

@Test func theDisclosureNamesTheServerThePersonEntered() {
    let text = CloudProvider.custom.disclosure(entered: "http://192.168.1.20:1234/v1")
    #expect(text.contains("192.168.1.20") && !text.contains("API key") && text.contains("That server handles"))
    #expect(CloudProvider.openai.disclosure.contains("api.openai.com") && CloudProvider.openai.disclosure.contains("using your own API key"))
    #expect(CloudProvider.anthropic.disclosure.contains("Anthropic (api.anthropic.com), using your own API key. Anthropic handles"))
}

@Test func serverAddressesSurviveTheSettingsFileAndAnOldFileHasNone() throws {
    var settings = RickSettings()
    settings.modelChain = ["custom", "local"]; settings.cloudBaseURLs = ["custom": "http://localhost:11434/v1"]
    let data = try settings.encoded()
    #expect(try RickSettings.decode(data).cloudBaseURLs == ["custom": "http://localhost:11434/v1"])
    #expect(String(decoding: data, as: UTF8.self).contains("cloud_base_urls"))
    #expect(try RickSettings.decode(Data(#"{"cloud_models":{"google":"x"}}"#.utf8)).cloudBaseURLs.isEmpty)
    let hand = try RickSettings.decode(Data(#"{"cloud_base_urls":{"custom":"http://a.test/v1"},"my_note":1}"#.utf8))
    #expect(hand.cloudBaseURLs["custom"] == "http://a.test/v1")
    #expect(String(decoding: try hand.encoded(), as: UTF8.self).contains("my_note"))
}

@Test func everyProviderIsARouteTheModelFlagKnows() {
    #expect(ModelArgument.providers == CloudProvider.allCases.map(\.rawValue))
    for provider in CloudProvider.allCases {
        #expect(RoutePreference(setting: provider.rawValue) == .cloud(provider))
        #expect(ModelArgument(provider.rawValue)?.route == provider.rawValue)
    }
    #expect(RoutePreference(setting: "mistral") == .local)
    #expect(ModelArgument.usage == "--model takes auto, local, pcc, anthropic[:ID], google[:ID], openai[:ID], minimax[:ID], openrouter[:ID] or custom[:ID].")
}

// MARK: Plans

@Test func aCustomServerNeedsAnAddressAndAModelAndConsentButNoKey() throws {
    let address = "http://localhost:1234/v1"
    #expect(plan(try makeRouter(.custom, entered: address, model: "llama3").0).targets == [.cloud(.custom), .local])
    let noAddress = plan(try makeRouter(.custom, model: "llama3").0)
    #expect(noAddress.targets == [.local] && noAddress.notice.contains("no server address"))
    let badAddress = plan(try makeRouter(.custom, entered: "localhost", model: "llama3").0)
    #expect(badAddress.targets == [.local])
    let noModel = plan(try makeRouter(.custom, entered: address).0)
    #expect(noModel.targets == [.local] && noModel.notice.contains("no model chosen"))
    let noConsent = plan(try makeRouter(.custom, consent: false, entered: address, model: "llama3").0)
    #expect(noConsent.targets == [.local] && noConsent.notice.contains("waiting for your OK"))
    #expect(plan(try makeRouter(.custom, online: false, entered: address, model: "llama3").0).targets == [.cloud(.custom), .local], "a server on this Mac needs no internet")
    #expect(plan(try makeRouter(.custom, online: false, entered: "https://llm.example.com/v1", model: "llama3").0).targets == [.local])
}

@Test func theKeyedProvidersStillNeedAKeyAndTheirDefaultModelIsEnough() throws {
    for provider in CloudProvider.allCases where provider != .custom {
        let (router, keychain) = try makeRouter(provider)
        #expect(plan(router).targets == [.local] && plan(router).notice.contains("no API key"))
        try keychain.save("k", for: provider.rawValue)
        #expect(plan(router).targets == [.cloud(provider), .local], "\(provider)")
    }
}

// MARK: Requests

@Test func openAIGoesToItsOwnAddressAsABearerWithMaxCompletionTokens() async throws {
    let key = stubKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: openAIText("Hi")) }
    let (router, keychain) = try makeRouter(.openai, session: session, key: key)
    defer { try? keychain.delete("openai") }
    try await send(through: router, .openai)
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(first.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
    #expect(first.body["model"] as? String == "gpt-5.6-terra" && first.body["max_completion_tokens"] != nil && first.body["max_tokens"] == nil)
}

@Test func openRouterGoesToItsOwnAddressWithTheChosenModel() async throws {
    let key = stubKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: openAIText("Hi")) }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: key, model: "deepseek/deepseek-v4-pro")
    defer { try? keychain.delete("openrouter") }
    try await send(through: router, .openrouter)
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
    #expect(first.body["model"] as? String == "deepseek/deepseek-v4-pro" && first.body["max_tokens"] != nil)
}

@Test func aCustomServerGetsNoAuthorizationWithoutAKeyAndABearerWithOne() async throws {
    let id = stubKey(), seen = Seen()
    let bare = StubCloud.session(key: id) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: openAIText("Hi")) }
    try await send(through: try makeRouter(.custom, session: bare, entered: "http://localhost:11434/v1/", model: "llama3").0, .custom)
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "http://localhost:11434/v1/chat/completions" && first.request.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(first.body["model"] as? String == "llama3" && first.body["max_tokens"] != nil)

    let key = stubKey(), withKey = Seen()
    let session = StubCloud.session(key: key) { request, body in withKey.add(request, body); return StubCloud.Reply(chunks: openAIText("Hi")) }
    let (router, keychain) = try makeRouter(.custom, session: session, key: key, entered: "https://llm.example.test/v1", model: "m")
    defer { try? keychain.delete("custom") }
    try await send(through: router, .custom)
    #expect(withKey.requests.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
}

@Test func aCustomServerWithoutConsentSendsNothingAndAMissingAddressIsSaidPlainly() async throws {
    let id = stubKey(), seen = Seen()
    let session = StubCloud.session(key: id) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: openAIText("Hi")) }
    await #expect(throws: ChatError.self) { try await send(through: try makeRouter(.custom, session: session, consent: false, entered: "http://localhost:1/v1", model: "m").0, .custom) }
    await #expect(throws: ChatError.self) { try await send(through: try makeRouter(.custom, session: session, model: "m").0, .custom) }
    #expect(seen.count == 0)
}

@Test func onlyADeepSeekServerEchoesReasoningBack() async throws {
    func sent(_ address: String) async throws -> [String: Any] {
        let id = stubKey(), seen = Seen()
        let session = StubCloud.session(key: id) { request, body in
            seen.add(request, body)
            return StubCloud.Reply(chunks: seen.count == 1 ? openAIToolCall(id: "c1", name: "probe", json: [#"{"query":"x"}"#], reasoning: "plan") : openAIText("Done"))
        }
        let backend = try await makeRouter(.custom, session: session, entered: address, model: "m").0.remote(.cloud(.custom), box: FailureBox())
        _ = try await runCloud(cloudLoop(backend.model, tools: [CloudProbe()]))
        return seen.requests.last?.body ?? [:]
    }
    let deepseek = try await sent("https://api.deepseek.com/v1"), other = try await sent("http://localhost:11434/v1")
    func replayed(_ body: [String: Any]) -> Bool { (body["messages"] as? [[String: Any]])?.contains { $0["reasoning_content"] != nil } ?? false }
    #expect(replayed(deepseek) && !replayed(other))
}

// MARK: MiniMax

private func minimaxBody(_ model: String, effort: String? = nil) async throws -> (request: URLRequest, body: [String: Any]) {
    let key = stubKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("Hi")) }
    var (router, keychain) = try makeRouter(.minimax, session: session, key: key, model: model)
    defer { try? keychain.delete("minimax") }
    router.efforts = effort.map { ["minimax": $0] } ?? [:]
    try await send(through: router, .minimax)
    return try #require(seen.requests.first)
}

@Test func miniMaxSpeaksTheMessagesApiAtItsOwnAddressWithABearerAndNoAnthropicHeaders() async throws {
    let sent = try await minimaxBody("MiniMax-M3")
    #expect(sent.request.url?.absoluteString == "https://api.minimax.io/anthropic/v1/messages")
    #expect(sent.request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer stub-") == true)
    #expect(sent.request.value(forHTTPHeaderField: "anthropic-version") == nil && sent.request.value(forHTTPHeaderField: "anthropic-beta") == nil)
    #expect(sent.body["model"] as? String == "MiniMax-M3" && sent.body["stream"] as? Bool == true)
}

@Test func miniMaxM3StaysOffUnlessAskedToThinkAndTheModelsThatAlwaysThinkAreLeftAlone() async throws {
    #expect(try await minimaxBody("MiniMax-M3").body["thinking"] == nil, "M3 is off when thinking is omitted")
    let m3 = try await minimaxBody("MiniMax-M3", effort: "high").body["thinking"] as? [String: Any]
    #expect(m3?["type"] as? String == "adaptive" && m3?["display"] == nil && m3?["block_binding"] == nil)
    #expect(try await minimaxBody("MiniMax-M3.1-Flash").body["thinking"] == nil)
    #expect(try await minimaxBody("MiniMax-M2.7").body["thinking"] == nil)
}

@Test func miniMaxM3AndM31FlashReadImagesAndTheM2ModelsDoNot() throws {
    func model(_ dialect: AnthropicDialect, _ id: String) -> AnthropicModel { AnthropicModel(transport: CloudTransport { "k" }, modelID: id, dialect: dialect) }
    #expect(model(.minimax, "MiniMax-M3").capabilities.contains(.vision) && model(.minimax, "MiniMax-M3.1-Flash").capabilities.contains(.vision))
    #expect(!model(.minimax, "MiniMax-M2.7").capabilities.contains(.vision) && model(.minimax, "MiniMax-M2.7").capabilities.contains(.toolCalling))
    #expect(model(.anthropic, "claude-sonnet-5-5").capabilities.contains(.vision))
}

@Test func theDefaultClaudeThinksOnlyBetweenToolCalls() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("Hi")) }
    try await send(through: try makeRouter(.anthropic, session: session, key: key).0, .anthropic)
    let first = try #require(seen.requests.first)
    #expect(first.body["model"] as? String == "claude-sonnet-5-5" && first.body["thinking"] as? [String: String] == ["type": "between_tools"])
}

@Test func claudeKeepsItsAdaptiveThinkingHeadersAndAddress() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("Hi")) }
    try await send(through: try makeRouter(.anthropic, session: session, key: key, model: "claude-opus-5-5").0, .anthropic)
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "https://api.anthropic.com/v1/messages" && first.request.value(forHTTPHeaderField: "x-api-key") == key)
    #expect(first.request.value(forHTTPHeaderField: "anthropic-version") == AnthropicModel.version && first.request.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(first.body["thinking"] as? [String: String] == ["type": "adaptive", "display": "summarized"])
}

@Test func nullUsageInAMiniMaxStreamIsTolerated() async throws {
    let key = stubKey()
    let chunks = sse([["type": "message_start", "message": ["usage": NSNull()]],
                      ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                      ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "ok"]],
                      ["type": "content_block_stop", "index": 0],
                      ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": NSNull()],
                      ["type": "message_stop"]])
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: chunks) }
    let (router, keychain) = try makeRouter(.minimax, session: session, key: key)
    defer { try? keychain.delete("minimax") }
    let backend = try await router.remote(.cloud(.minimax), box: FailureBox())
    var budget = TurnBudget(); budget.rounds = 1
    let outcome = try await runCloud(TurnLoop(model: backend.model, tools: [], options: GenerationOptions(), reasons: false, budget: budget, pause: { _ in }) { _ in })
    #expect(!outcome.added.isEmpty)
}

@Test func miniMaxThinkingComesBackUnchangedOnTheNextRound() async throws {
    let key = stubKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_1", name: "probe", json: [#"{"query":"a"}"#], signature: "SIG-M")) : StubCloud.Reply(chunks: claudeText("done"))
    }
    let (router, keychain) = try makeRouter(.minimax, session: session, key: key)
    defer { try? keychain.delete("minimax") }
    let backend = try await router.remote(.cloud(.minimax), box: FailureBox())
    _ = try await runCloud(cloudLoop(backend.model, tools: [CloudProbe()]))
    let second = try #require(seen.requests.dropFirst().first)
    let blocks = (second.body["messages"] as? [[String: Any]])?.flatMap { $0["content"] as? [[String: Any]] ?? [] } ?? []
    let thinking = try #require(blocks.first { $0["type"] as? String == "thinking" })
    #expect(thinking["thinking"] as? String == "Let me look." && thinking["signature"] as? String == "SIG-M")
}

// MARK: Listing

@Test func anOpenAICompatibleListIsSortedDedupedAndKeepsTheContextItReports() async throws {
    let id = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: id) { request, body in
        seen.add(request, body)
        return json(["data": [["id": "b-model", "context_length": 8_192], ["id": "A-model", "max_model_len": 4_096], ["id": "b-model"], ["id": "c", "context_window": 1_000], ["id": "d", "max_context_length": 2_000], ["id": ""]]])
    }
    let (router, _) = try makeRouter(.custom, session: session, entered: "http://localhost:11434/v1", model: "A-model")
    let models = await router.listedModels(.custom)
    #expect(models == [ListedModel(id: "A-model", contextTokens: 4_096), ListedModel(id: "b-model", contextTokens: 8_192), ListedModel(id: "c", contextTokens: 1_000), ListedModel(id: "d", contextTokens: 2_000)])
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "http://localhost:11434/v1/models" && first.request.value(forHTTPHeaderField: "Authorization") == nil)
}

@Test func theOpenAIListDropsWhatIsNotForChat() async throws {
    let key = stubKey()
    let session = StubCloud.session(key: key) { _, _ in json(["data": ["gpt-5.6-sol", "text-embedding-3-large", "whisper-1", "o4-mini", "dall-e-3", "gpt-realtime-2", "tts-1", "gpt-5.6-luna", "gpt-6.1-sol", "gpt-6-astra", "gpt-5.5-pro"].map { ["id": $0] }]) }
    let (router, keychain) = try makeRouter(.openai, session: session, key: key)
    defer { try? keychain.delete("openai") }
    #expect(await router.listedModels(.openai).map(\.id) == ["gpt-5.6-luna", "gpt-5.6-sol", "gpt-6-astra", "gpt-6.1-sol", "o4-mini"])
}

@Test func aHugeListStaysWhole() async throws {
    let key = stubKey()
    let session = StubCloud.session(key: key) { _, _ in json(["data": (0..<5_000).map { ["id": "vendor/model-\($0)", "context_length": 32_000 + $0] }]) }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: key)
    defer { try? keychain.delete("openrouter") }
    let models = await router.listedModels(.openrouter)
    #expect(models.count == 5_000 && models.first?.id == "vendor/model-0" && models.last?.id == "vendor/model-999")
}

@Test func theAnthropicListFollowsItsPagesWithItsOwnHeaders() async throws {
    let key = freshKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return request.url?.query?.contains("after_id=m2") == true
            ? json(["data": [["id": "m3", "max_input_tokens": 1_000_000]], "has_more": false, "last_id": "m3"])
            : json(["data": [["id": "m2", "max_input_tokens": 200_000], ["id": "m1"]], "has_more": true, "last_id": "m2"])
    }
    let (router, keychain) = try makeRouter(.anthropic, session: session, key: key)
    defer { try? keychain.delete("anthropic") }
    #expect(await router.listedModels(.anthropic) == [ListedModel(id: "m1"), ListedModel(id: "m2", contextTokens: 200_000), ListedModel(id: "m3", contextTokens: 1_000_000)])
    let first = try #require(seen.requests.first)
    #expect(seen.count == 2 && first.request.url?.path == "/v1/models" && first.request.url?.query?.contains("limit=1000") == true)
    #expect(first.request.value(forHTTPHeaderField: "x-api-key") == key && first.request.value(forHTTPHeaderField: "anthropic-version") == AnthropicModel.version)
}

@Test func theGeminiListKeepsOnlyWhatGeneratesContentAndStripsThePrefix() async throws {
    let key = "AIza" + UUID().uuidString, seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return request.url?.query?.contains("pageToken=next") == true
            ? json(["models": [["name": "models/gemini-b", "inputTokenLimit": 65_536, "supportedGenerationMethods": ["generateContent"]]]])
            : json(["models": [["name": "models/gemini-a", "inputTokenLimit": 1_048_576, "supportedGenerationMethods": ["generateContent", "countTokens"]],
                               ["name": "models/embedding-001", "inputTokenLimit": 2_048, "supportedGenerationMethods": ["embedContent"]]], "nextPageToken": "next"])
    }
    let (router, keychain) = try makeRouter(.google, session: session, key: key)
    defer { try? keychain.delete("google") }
    #expect(await router.listedModels(.google) == [ListedModel(id: "gemini-a", contextTokens: 1_048_576), ListedModel(id: "gemini-b", contextTokens: 65_536)])
    #expect(seen.requests.first?.request.url?.path == "/v1beta/models" && seen.requests.first?.request.value(forHTTPHeaderField: "x-goog-api-key") == key)
}

@Test func theMiniMaxListIsReadFromItsAnthropicAddress() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return json(["data": [["id": "MiniMax-M3"], ["id": "MiniMax-M2.7"]], "has_more": false]) }
    let (router, keychain) = try makeRouter(.minimax, session: session, key: key)
    defer { try? keychain.delete("minimax") }
    #expect(await router.listedModels(.minimax).map(\.id) == ["MiniMax-M2.7", "MiniMax-M3"])
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.path == "/anthropic/v1/models" && first.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
}

@Test func aFailedListFallsBackToTheBuiltInNamesAndIsNotAskedAgainUntilItsMemoryEnds() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(status: 500, chunks: ["boom"]) : seen.count == 2 ? json(["unexpected": true]) : json(["data": [["id": "live-1"]]])
    }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: key, catalog: CloudModelList(failureMemory: .milliseconds(300)))
    defer { try? keychain.delete("openrouter") }
    let builtIn = CloudProvider.openrouter.models.map { ListedModel(id: $0) }
    #expect(await router.listedModels(.openrouter) == builtIn && seen.count == 1)
    #expect(await router.listedModels(.openrouter) == builtIn && seen.count == 1, "a failure is remembered, so a turn does not wait on it again")
    #expect(await router.contextTokens(.openrouter) == CloudProvider.openrouter.defaultContextTokens && seen.count == 1)
    try await Task.sleep(for: .milliseconds(400))
    #expect(await router.listedModels(.openrouter) == builtIn && seen.count == 2, "asked again once the memory ends, and a bad answer counts as a failure")
    #expect(await router.listedModels(.openrouter, refresh: true).map(\.id) == ["live-1"] && seen.count == 3, "refresh ignores the memory")
    #expect(await router.listedModels(.openrouter).map(\.id) == ["live-1"] && seen.count == 3, "a good list is remembered")
    #expect(await router.listedModels(.openrouter, refresh: true).map(\.id) == ["live-1"] && seen.count == 4)
}

@Test func aMissingKeyIsNotRememberedAsAFailure() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return json(["data": [["id": "live"]]]) }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: nil)
    defer { try? keychain.delete("openrouter") }
    #expect(await router.listedModels(.openrouter).map(\.id) == CloudProvider.openrouter.models)
    try keychain.save(key, for: "openrouter")
    #expect(await router.listedModels(.openrouter).map(\.id) == ["live"] && seen.count == 1)
}

@Test func prefetchingReadsTheListOfEachProviderATurnCouldUseOnce() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return json(["data": [["id": "m", "context_length": 4_096]]]) }
    var (router, keychain) = try makeRouter(.openrouter, session: session, key: key, model: "m")
    defer { try? keychain.delete("openrouter") }
    await router.prefetchModels()
    #expect(seen.count == 1)
    #expect(await router.window(of: .cloud(.openrouter), local: 1_000) == 4_096 && seen.count == 1, "the first turn finds it ready")
    router.chain = [ChainEntry(route: .local)]
    router.catalog = CloudModelList()
    await router.prefetchModels()
    #expect(seen.count == 1, "nothing is read when no cloud model can be chosen")
    router.chain = [ChainEntry(route: .auto)]
    await router.prefetchModels()
    #expect(seen.count == 2, "auto reads only the providers that have consent and a key")
}

@Test func readersOfOneListAtTheSameTimeShareASingleRequestAndARefreshAfterwardsAsksAgain() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        var reply = json(["data": [["id": "live-1"]]])
        reply.gap = .milliseconds(200)
        return reply
    }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: key)
    defer { try? keychain.delete("openrouter") }
    async let first = router.listedModels(.openrouter)
    async let second = router.listedModels(.openrouter)
    let (a, b) = await (first, second)
    #expect(a.map(\.id) == ["live-1"] && a == b && seen.count == 1)
    #expect(await router.listedModels(.openrouter, refresh: true).map(\.id) == ["live-1"] && seen.count == 2)
}

@Test func theFirstLineTimeoutFollowsWhetherAWireSpeaksFirst() async throws {
    func limit(_ provider: CloudProvider, _ model: String, effort: String? = nil, entered: String? = nil) async throws -> Duration? {
        let key = stubKey()
        let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(status: 500) }
        var (router, keychain) = try makeRouter(provider, session: session, key: key, entered: entered, model: model)
        defer { try? keychain.delete(provider.rawValue) }
        router.efforts = effort.map { [provider.rawValue: $0] } ?? [:]
        let made = try await router.remote(.cloud(provider), box: FailureBox()).model
        let transport = (made as? RecordedModel<AnthropicModel>)?.base.transport ?? (made as? RecordedModel<GoogleModel>)?.base.transport ?? (made as? RecordedModel<OpenAIChatModel>)?.base.transport
        return try #require(transport).firstLineTimeout
    }
    #expect(try await limit(.anthropic, "claude-sonnet-5-5") == CloudTransport.firstLineTimeout)
    #expect(try await limit(.openrouter, "vendor/model") == CloudTransport.firstLineTimeout)
    #expect(try await limit(.custom, "m", entered: "http://localhost:8000/v1") == nil, "a local server may need long to load a model")
    #expect(try await limit(.openai, "gpt-5.6-sol") == CloudTransport.silentFirstLineTimeout)
    #expect(try await limit(.openai, "gpt-5.6-sol", effort: "high") == nil, "a level above the quickest has no limit")
    #expect(try await limit(.google, "gemini-4-argon") == CloudTransport.silentFirstLineTimeout)
    #expect(try await limit(.google, "gemini-4-argon", effort: "high") == nil, "a level above the quickest has no limit")
    #expect(try await limit(.minimax, "MiniMax-M3") == CloudTransport.silentFirstLineTimeout)
    #expect(try await limit(.minimax, "MiniMax-M3", effort: "high") == nil, "a level above the quickest has no limit")
}

@Test func anUnreachableServerFallsBackToTheBuiltInNames() async throws {
    let key = stubKey()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(failure: .notConnectedToInternet) }
    let (router, keychain) = try makeRouter(.google, session: session, key: key)
    defer { try? keychain.delete("google") }
    #expect(await router.listedModels(.google).map(\.id) == CloudProvider.google.models)
}

@Test func nothingIsAskedOfAProviderWithoutConsentOrWhileOfflineOrWithoutAKeyOrAnAddress() async throws {
    let key = stubKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return json(["data": [["id": "live"]]]) }
    let builtIn = CloudProvider.openai.models
    let noConsent = try makeRouter(.openai, session: session, key: key, consent: false)
    defer { try? noConsent.1.delete("openai") }
    #expect(await noConsent.0.listedModels(.openai).map(\.id) == builtIn)
    let offline = try makeRouter(.openai, session: session, key: key, online: false)
    defer { try? offline.1.delete("openai") }
    #expect(await offline.0.listedModels(.openai).map(\.id) == builtIn)
    let noKey = try makeRouter(.openai, session: session).0, noAddress = try makeRouter(.custom, session: session).0
    #expect(await noKey.listedModels(.openai).map(\.id) == builtIn)
    #expect(await noAddress.listedModels(.custom).isEmpty)
    #expect(seen.count == 0)
}

@Test func withdrawingConsentHidesAnEarlierListToo() async throws {
    let key = stubKey(), consent = ConsentLedger([.openrouter])
    let session = StubCloud.session(key: key) { _, _ in json(["data": [["id": "live"]]]) }
    let keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
    try keychain.save(key, for: "openrouter")
    defer { try? keychain.delete("openrouter") }
    var router = ModelRouter(preference: .cloud(.openrouter), consent: consent, health: RouteHealth(), keychain: keychain, session: session)
    router.online = { true }; router.catalog = CloudModelList()
    #expect(await router.listedModels(.openrouter).map(\.id) == ["live"])
    consent.replace(with: [])
    #expect(await router.listedModels(.openrouter).map(\.id) == CloudProvider.openrouter.models)
}

@Test func forgettingAllKeysClearsEveryProviderAndNothingElse() throws {
    let keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
    for provider in CloudProvider.allCases { try keychain.save("key-\(provider.rawValue)", for: provider.rawValue) }
    try keychain.save("kept", for: "not-a-provider")
    try CloudProvider.forgetAllKeys(keychain: keychain)
    #expect(try CloudProvider.allCases.allSatisfy { try keychain.read($0.rawValue) == nil })
    #expect(try keychain.read("not-a-provider") == "kept")
    try CloudProvider.forgetAllKeys(keychain: keychain)
}

// MARK: Context size

@Test func theContextWindowComesFromTheListWhenKnownElseFromTheKindOfProvider() async throws {
    let id = stubKey()
    let session = StubCloud.session(key: id) { _, _ in json(["data": [["id": "tiny", "max_model_len": 8_192], ["id": "huge", "context_length": 5_000_000], ["id": "silent"]]]) }
    let address = "http://localhost:8000/v1", shared = CloudModelList()
    func window(_ model: String, listed: Bool) async throws -> Int {
        let (router, _) = try makeRouter(.custom, session: session, entered: address, model: model, catalog: listed ? shared : CloudModelList())
        return try await router.remote(.cloud(.custom), box: FailureBox()).contextSize
    }
    #expect(try await window("tiny", listed: false) == 8_192)
    #expect(try await window("huge", listed: true) == ModelRouter.cloudContextTokens)
    #expect(try await window("silent", listed: true) == 8_192)
}

@Test func theFirstRemoteBackendReadsTheListOnceBeforeSizingAndANewRouterReusesIt() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return json(["data": [["id": "tiny", "context_length": 4_096]]]) }
    let shared = CloudModelList()
    let (first, keychain) = try makeRouter(.openrouter, session: session, key: key, model: "tiny", catalog: shared)
    defer { try? keychain.delete("openrouter") }
    #expect(try await first.remote(.cloud(.openrouter), box: FailureBox()).contextSize == 4_096 && seen.count == 1)
    #expect(await first.window(of: .cloud(.openrouter), local: 1_000) == 4_096 && seen.count == 1)
}

@Test func sizingNeverWaitsOnTheNetworkOfferingOnlyTheDefaultWhenOfflineOrWithoutConsent() async throws {
    let key = stubKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return json(["data": [["id": "m", "context_length": 4_096]]]) }
    let offline = try makeRouter(.openrouter, session: session, key: key, online: false, model: "m"), unconsented = try makeRouter(.openrouter, session: session, key: key, consent: false, model: "m")
    defer { try? offline.1.delete("openrouter"); try? unconsented.1.delete("openrouter") }
    #expect(await offline.0.window(of: .cloud(.openrouter), local: 1_000) == ModelRouter.cloudContextTokens)
    #expect(await unconsented.0.window(of: .cloud(.openrouter), local: 1_000) == ModelRouter.cloudContextTokens)
    #expect(seen.count == 0)
}

@Test func aCloudReplyIsNeverAskedToExceedAQuarterOfTheWindow() async throws {
    let (small, keychain) = try makeRouter(.custom, entered: "http://localhost:8000/v1", model: "m")
    defer { try? keychain.delete("custom") }
    let backend = try await small.remote(.cloud(.custom), box: FailureBox())
    #expect(backend.options(maximumResponseTokens: ModelRouter.cloudReplyTokens).maximumResponseTokens == 2_048)
    #expect(backend.options(maximumResponseTokens: 512).maximumResponseTokens == 512)
    #expect(localBackend().options(maximumResponseTokens: ModelRouter.cloudReplyTokens).maximumResponseTokens == ModelRouter.cloudReplyTokens)
}

@Test func hostedProvidersDefaultToTheWorkingBudgetAndCustomToASmallWindow() async throws {
    let key = stubKey()
    let (hosted, keychain) = try makeRouter(.openai, key: key)
    defer { try? keychain.delete("openai") }
    #expect(try await hosted.remote(.cloud(.openai), box: FailureBox()).contextSize == 200_000)
    #expect(await hosted.window(of: .cloud(.openai), local: 4_096) == 200_000)
    let (custom, _) = try makeRouter(.custom, entered: "http://localhost:8000/v1", model: "m")
    #expect(await custom.window(of: .cloud(.custom), local: 4_096) == 8_192)
}

@Test func aListingSaysWhetherTheProviderGaveTheListAndAFailedRefreshDoesNotClaimIt() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 2 ? StubCloud.Reply(status: 500, chunks: ["boom"]) : json(["data": [["id": "live-1"]]])
    }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: key)
    defer { try? keychain.delete("openrouter") }
    let first = await router.listing(.openrouter)
    #expect(first.read && first.models.map(\.id) == ["live-1"])
    let failed = await router.listing(.openrouter, refresh: true)
    #expect(!failed.read && failed.models.map(\.id) == CloudProvider.openrouter.models)
    #expect(await router.listing(.openrouter).read, "the last good list is still remembered")
    var offline = router
    offline.online = { false }
    let withheld = await offline.listing(.openrouter)
    #expect(!withheld.read && withheld.models.map(\.id) == CloudProvider.openrouter.models)
}

@Test func prefetchingAfterTheNetworkReturnsAsksAgainForListsThatFailed() async throws {
    let key = stubKey(), seen = Seen(lists: true)
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(status: 500, chunks: ["boom"]) : json(["data": [["id": "live-1"]]])
    }
    let (router, keychain) = try makeRouter(.openrouter, session: session, key: key)
    defer { try? keychain.delete("openrouter") }
    await router.prefetchModels()
    await router.prefetchModels()
    #expect(seen.count == 1, "a failed list is not asked for again right away")
    await router.prefetchModels(retryingFailures: true)
    let after = await router.listing(.openrouter)
    #expect(seen.count == 2 && after.read)
}
