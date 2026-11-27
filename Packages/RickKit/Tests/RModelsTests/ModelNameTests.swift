import RHome
import Foundation
import Testing
@testable import RModels

@Test(arguments: [
    ("claude-sonnet-5-5", "Sonnet 5.5"), ("claude-opus-5-5", "Opus 5.5"), ("claude-fable-5-1", "Fable 5.1"), ("claude-haiku-5-5", "Haiku 5.5"),
    ("gpt-5.6-terra", "GPT-5.6 Terra"), ("gpt-5.6-sol", "GPT-5.6 Sol"), ("gemini-3.8-flash", "Gemini 3.8 Flash"), ("gemini-4-argon", "Gemini 4 Argon"),
    ("gemini-3.5-flash-lite", "Gemini 3.5 Flash Lite"), ("MiniMax-M3", "MiniMax M3"), ("MiniMax-M3.1-Flash", "MiniMax M3.1 Flash"),
    ("gpt-image-2", "GPT Image 2"), ("gpt-image-1-mini", "GPT Image 1 Mini"), ("gemini-nano-banana-2.1", "Gemini Nano Banana 2.1"),
    ("claude-3-5-sonnet-20241022", "Claude 3.5 Sonnet 20241022"), ("gpt-4o", "GPT-4o"), ("o1-2024-12-17", "O1 2024 12 17"),
    ("llama3:8b", "Llama3 8B"), ("qwen2.5-coder:32b-instruct", "Qwen2.5 Coder 32B Instruct"), ("illustration", "Illustration"),
])
func titles(id: String, title: String) { #expect(ModelName(id).title == title) }

@Test func openRouterIdsKeepTheMakerAsVendor() {
    #expect(ModelName("anthropic/claude-sonnet-5.5").title == "Sonnet 5.5")
    #expect(ModelName("anthropic/claude-sonnet-5.5").vendor == "Anthropic")
    #expect(ModelName("openai/gpt-6.1-sol").title == "GPT-6.1 Sol")
    #expect(ModelName("openai/gpt-6.1-sol").vendor == "OpenAI")
    #expect(ModelName("deepseek/deepseek-v4-pro") == ModelName("deepseek/deepseek-v4-pro"))
    #expect(ModelName("deepseek/deepseek-v4-pro").vendor == "Deepseek")
    #expect(ModelName("claude-sonnet-5-5").vendor == nil)
    #expect(ModelName("meta/llama/llama-4:free").title == "Llama 4 Free")
}

@Test func everyBuiltInIdGetsAReadableName() {
    let ids = CloudProvider.allCases.flatMap(\.models) + ImageProvider.allCases.flatMap(\.models)
    #expect(ids.count > 30)
    for id in ids {
        let name = ModelName(id)
        #expect(!name.title.isEmpty, "\(id)")
        #expect(!name.title.contains("-") || name.title.hasPrefix("GPT-"), "\(id) -> \(name.title)")
        #expect(!name.title.contains("/"), "\(id) -> \(name.title)")
    }
}

@Test func oddIdsNeverCrashOrComeBackEmpty() {
    for id in ["", " ", "-", "---", "/", "//", "a/", "/a", ":", "claude-", "claude", "gpt", "gpt-", "-5-5", "5-5", "日本語-モデル-2", "🙂", "a b c", String(repeating: "x-1-", count: 5_000), String(repeating: "a", count: 100_000)] {
        let name = ModelName(id)
        #expect(!name.title.isEmpty || id.isEmpty, "\(id.prefix(20))")
    }
    #expect(ModelName("").title == "")
    #expect(ModelName("---").title == "---")
    #expect(ModelName("日本語-モデル-2").title == "日本語 モデル 2")
    #expect(ModelName("5-5").title == "5.5")
    #expect(ModelName("claude").title == "Claude")
}

// MARK: Recommended and the rest

@Test func recommendedComeFirstInBuiltInOrderAndNothingRepeats() {
    let listed = ["zeta", "claude-haiku-5-5", "alpha", "claude-fable-5-1", "alpha", "claude-sonnet-5-5", "claude-fable-5-1"].map { ListedModel(id: $0, contextTokens: 100) }
    let sections = CloudProvider.anthropic.sections(of: listed)
    #expect(sections.recommended.map(\.id) == ["claude-fable-5-1", "claude-sonnet-5-5", "claude-haiku-5-5"])
    #expect(sections.others.map(\.id) == ["zeta", "alpha"])
    #expect(sections.recommended.allSatisfy { $0.contextTokens == 100 })
}

@Test func aBuiltInNameTheProviderDoesNotListIsNotOffered() {
    let sections = CloudProvider.openai.sections(of: [ListedModel(id: "gpt-5.6-terra"), ListedModel(id: "o4-mini")])
    #expect(sections.recommended.map(\.id) == ["gpt-5.6-terra"])
    #expect(sections.others.map(\.id) == ["o4-mini"])
}

@Test func theFallbackListIsAllRecommendedAndACustomServerHasNone() {
    for provider in CloudProvider.allCases {
        let sections = provider.sections(of: provider.models.map { ListedModel(id: $0) })
        #expect(sections.recommended.map(\.id) == provider.models)
        #expect(sections.others.isEmpty)
    }
    let custom = CloudProvider.custom.sections(of: [ListedModel(id: "llama3:8b"), ListedModel(id: "llama3:8b")])
    #expect(custom.recommended.isEmpty)
    #expect(custom.others.map(\.id) == ["llama3:8b"])
    #expect(CloudProvider.anthropic.sections(of: []).recommended.isEmpty)
}

@Test func aHugeListingIsSplitInOnePass() {
    let listed = (0..<200_000).map { ListedModel(id: "model-\($0 % 150_000)") }
    let sections = CloudProvider.openrouter.sections(of: listed)
    #expect(sections.others.count == 150_000)
}

// MARK: Connect

private struct Refused: Error {}

@Test func connectSavesTheKeyAndRecordsTheOKTogether() throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    var consent: [Bool] = []
    try CloudProvider.openai.connect(key: "  sk-test \n", keychain: keychain) { consent.append($0) }
    #expect(try keychain.read("openai") == "sk-test")
    #expect(consent == [true])
}

@Test func aFailedConsentWriteRestoresTheEarlierKey() throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    try keychain.save("old", for: "google")
    #expect(throws: Refused.self) { try CloudProvider.google.connect(key: "new", keychain: keychain) { _ in throw Refused() } }
    #expect(try keychain.read("google") == "old")
    #expect(throws: Refused.self) { try CloudProvider.openai.connect(key: "new", keychain: keychain) { _ in throw Refused() } }
    #expect(try keychain.read("openai") == nil)
}

@Test func connectNeedsAKeyExceptForAServerThatTakesNone() throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    var consent: [Bool] = []
    #expect(throws: (any Error).self) { try CloudProvider.anthropic.connect(key: "   ", keychain: keychain) { consent.append($0) } }
    #expect(consent.isEmpty)
    try CloudProvider.custom.connect(key: "", keychain: keychain) { consent.append($0) }
    #expect(consent == [true])
    #expect(try keychain.read("custom") == nil)
}

@Test func disconnectWithdrawsTheOKAndDeletesTheKey() throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    try keychain.save("sk", for: "minimax")
    var consent: [Bool] = []
    try CloudProvider.minimax.disconnect(keychain: keychain) { consent.append($0) }
    #expect(consent == [false])
    #expect(try keychain.read("minimax") == nil)
    try CloudProvider.minimax.disconnect(keychain: keychain) { consent.append($0) }
}

@Test func connectedMeansKeyAndConsentAndEarlierUsersCountAsConnected() {
    let consent = ConsentLedger([.anthropic, .custom])
    #expect(CloudProvider.anthropic.isConnected(keyed: [.anthropic], consent: consent))
    #expect(!CloudProvider.anthropic.isConnected(keyed: [], consent: consent))
    #expect(!CloudProvider.openai.isConnected(keyed: [.openai], consent: consent))
    #expect(CloudProvider.custom.isConnected(keyed: [], consent: consent))
    #expect(!CloudProvider.custom.isConnected(keyed: [.custom], consent: ConsentLedger()))
}
