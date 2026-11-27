import RHome
import Foundation
import FoundationModels
import Testing
import os
@testable import RChat
@testable import RModels

private struct Setup {
    let router: ModelRouter
    let keychain: Keychain

    init(_ selection: SelectedModel? = .cloud(.anthropic, id: "claude-sonnet-5-5"), key: String?, consent: Bool = true, online: Bool = true, session: URLSession = .shared) throws {
        keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
        if let key { try keychain.save(key, for: "anthropic") }
        var router = ModelRouter(selection: selection, consent: ConsentLedger(consent ? [.anthropic] : []), keychain: keychain, session: session)
        router.online = { online }; router.pccReady = { false }
        self.router = router
    }

    func local(_ activations: Activations = Activations()) -> DeferredBackend { activations.deferred(EchoModel()) }
}

private final class Activations: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { count.withLock { $0 } }
    func deferred(_ model: EchoModel) -> DeferredBackend {
        DeferredBackend(contextSize: 8_192) { [self] in count.withLock { $0 += 1 }; return localBackend(model) }
    }
}

private func ask(_ backend: LocalBackend) async throws -> String {
    try await LanguageModelSession(model: backend.model).respond(to: "hi").content
}

@Test func theSelectedCloudModelRunsSubAgentsAndSideJobs() async throws {
    let key = freshKey()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: claudeText("Cloud says hi.")) }
    let setup = try Setup(key: key, session: session)
    defer { try? setup.keychain.delete("anthropic") }
    let backend = try #require(await setup.router.sideBackend(local: setup.local()))
    #expect(try await ask(backend) == "Cloud says hi.")
    #expect(backend.contextSize == ModelRouter.cloudContextTokens && backend.supportsImages)
    #expect(backend.modelStall == ModelRouter.cloudKeepAliveStall, "Anthropic pings throughout, so silence is a stall sooner")
    #expect(backend.options(maximumResponseTokens: 256).maximumResponseTokens == ModelRouter.cloudReplyTokens)
}

@Test func withNoModelSelectedASideJobIsOffAndAWorkerRefusesWithTheReason() async throws {
    let activations = Activations()
    let setup = try Setup(nil, key: nil)
    defer { try? setup.keychain.delete("anthropic") }
    #expect(await setup.router.sideBackend(local: setup.local(activations)) == nil)
    let worker = await setup.router.workerBackend(local: setup.local(activations))
    await #expect(throws: (any Error).self) { try await ask(worker) }
    #expect(activations.value == 0, "Apple's model is never the stand-in")
}

@Test func aWorkerThatRefusesReadsImagesOnlyIfTheSelectedModelDoes() async throws {
    let unready = try Setup(key: nil)
    defer { try? unready.keychain.delete("anthropic") }
    #expect(await unready.router.workerBackend(local: unready.local()).supportsImages, "a vision model that cannot start still refuses with its reason, not with a claim it has no images")
    let none = try Setup(nil, key: nil)
    defer { try? none.keychain.delete("anthropic") }
    #expect(await none.router.workerBackend(local: none.local()).supportsImages == false)
}

@Test func aModelThatCannotStartDoesNotMoveASideJobToAnotherModel() async throws {
    let activations = Activations()
    for setup in [try Setup(key: nil), try Setup(key: freshKey(), consent: false), try Setup(key: freshKey(), online: false)] {
        defer { try? setup.keychain.delete("anthropic") }
        #expect(await setup.router.sideBackend(local: setup.local(activations)) == nil)
    }
    #expect(activations.value == 0)
}

@Test func appleAsTheSelectedModelIsTheOnlyCaseThatLoadsTheOnDeviceModel() async throws {
    let activations = Activations()
    var setup = try Setup(.apple, key: nil)
    defer { try? setup.keychain.delete("anthropic") }
    guard AppleSystemModel.status.isAvailable else { return }
    _ = try await setup.router.backend(local: setup.local(activations))
    #expect(activations.value == 1)
    setup = try Setup(key: nil)
    _ = try? await setup.router.backend(local: setup.local(activations))
    #expect(activations.value == 1)
}

@Test func theSelectionRoundTripsThroughItsSettingAndNothingElseParses() {
    for text in ["apple", "pcc", "anthropic:claude-sonnet-5-5", "openrouter:meta/llama:free"] { #expect(SelectedModel(setting: text)?.setting == text) }
    for text in ["", "local", "auto", "anthropic", "anthropic:", "mistral:x", "pcc:x"] { #expect(SelectedModel(setting: text) == nil) }
    #expect(RickSettings().model == nil)
}

@Test func aModelWithNoToolsOrASmallWindowCanOnlyChat() {
    #expect(ModelCapabilities(window: 200_000, vision: true).chatOnlyNotice == nil)
    #expect(ModelCapabilities(window: 200_000, vision: true, tools: false).chatOnlyNotice == "This model can’t use tools")
    #expect(!ModelCapabilities(window: ModelCapabilities.minimumToolWindow - 1, vision: false).canUseTools)
    #expect(ModelCapabilities(window: ModelCapabilities.minimumToolWindow, vision: false).canUseTools)
}

@Test func onlyAKnownLackOfToolsOrAKnownSmallWindowMakesAModelChatOnly() async throws {
    #expect(ModelCapabilities(window: 8_192, vision: false, windowKnown: false).canUseTools)
    #expect(!ModelCapabilities(window: 8_192, vision: false, tools: false, windowKnown: false).canUseTools)
    for id in ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5", "claude-fable-5-1", "claude-opus-5", "claude-sonnet-5", "claude-never-heard-of-it"] {
        let traits = ModelCatalog.traits(.anthropic, id)
        #expect(traits.tools != false && traits.images == true, "\(id)")
    }
    let router = try Setup(.cloud(.anthropic, id: "claude-haiku-5-5"), key: nil, consent: false).router
    let capabilities = try #require(await router.capabilities(local: 8_192, localSeesImages: false))
    #expect(capabilities.canUseTools && capabilities.chatOnlyNotice == nil && capabilities.vision)
    let unknown = try Setup(.cloud(.anthropic, id: "claude-future-9"), key: nil, consent: false).router
    #expect(try #require(await unknown.capabilities(local: 8_192, localSeesImages: false)).canUseTools)
}

@Test func theBlockerNamesWhyTheSelectedModelCannotStartAndNeverPicksAnother() throws {
    #expect(try Setup(nil, key: nil).router.blocker() == .noModelSelected)
    #expect(try Setup(key: nil).router.blocker()?.kind == .notReady)
    #expect(try Setup(key: freshKey(), consent: false).router.blocker()?.kind == .notReady)
    #expect(try Setup(key: freshKey(), online: false).router.blocker()?.kind == .offline)
    #expect(try Setup(key: freshKey()).router.blocker() == nil)
}

@Test func aSpokenTurnAsksForTheQuickestLevelWhateverSettingsHold() throws {
    var router = try Setup(key: freshKey()).router
    router.efforts = ["anthropic": "high"]
    #expect(router.effort(.anthropic) == .high)
    router.quickReasoning = true
    #expect(router.effort(.anthropic) == Effort.quickest(of: Effort.levels(provider: "anthropic", modelID: "claude-sonnet-5-5")))
}
