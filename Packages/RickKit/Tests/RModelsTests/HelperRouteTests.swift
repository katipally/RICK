import Foundation
import FoundationModels
import Testing
@testable import RChat
import RHome
@testable import RModels

private struct Rig {
    let router: ModelRouter
    let health = RouteHealth()
    let seen = Seen()
    let keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")

    init(consent: Set<CloudProvider> = [.anthropic, .minimax], privateCloud: Bool = false, online: Bool = true, keyed: [CloudProvider] = [.anthropic, .minimax]) throws {
        let key = freshKey(), seen = seen
        for provider in keyed { try keychain.save(key, for: provider.rawValue) }
        let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("Helper says hi.")) }
        var router = ModelRouter(preference: .local, consent: ConsentLedger(consent, privateCloud: privateCloud), health: health, keychain: keychain, session: session)
        router.online = { online }; router.pccReady = { false }
        self.router = router
    }

    func backend(_ choice: HelperChoice, images: Bool = false) async -> LocalBackend? {
        await router.helperBackend(choice, images: images, localWindow: 8_192, localSeesImages: false)
    }

    func cleanUp() { for provider in CloudProvider.allCases { try? keychain.delete(provider.rawValue) } }
}

@Test func auxModelsDecodeWithAndWithoutTheirKeyAndAnOldHelperModelBecomesTheFastSlot() throws {
    #expect(try RickSettings.decode(Data("{}".utf8)).auxModels.isEmpty)
    var settings = RickSettings()
    settings.auxModels = ["fast": "openrouter:meta/llama:free", "voice": "local"]
    let back = try RickSettings.decode(settings.encoded())
    #expect(back.auxModels == ["fast": "openrouter:meta/llama:free", "voice": "local"])
    #expect(String(decoding: try settings.encoded(), as: UTF8.self).contains("aux_models"))
    #expect(try RickSettings.decode(Data(#"{"helper_model":"local"}"#.utf8)).auxModels == ["fast": "local"])
    #expect(try RickSettings.decode(Data(#"{"helper_model":"same"}"#.utf8)).auxModels.isEmpty)
    #expect(try RickSettings.decode(Data(#"{"model_chain":["local"],"helper_model":"local"}"#.utf8)).auxModels.isEmpty, "a file that has a chain is already current")
}

@Test func aHelperChoiceReadsWhatSettingsStoresAndNothingElse() {
    #expect(HelperChoice(setting: "same") == .same && HelperChoice(setting: "local") == .local && HelperChoice(setting: "pcc") == .pcc)
    #expect(HelperChoice(setting: "anthropic:claude-sonnet-5-5") == .cloud(.anthropic, model: "claude-sonnet-5-5"))
    #expect(HelperChoice(setting: "openrouter:meta/llama:free") == .cloud(.openrouter, model: "meta/llama:free"), "only the first colon splits")
    #expect(HelperChoice(setting: "anthropic") == .cloud(.anthropic, model: "") && HelperChoice(setting: "anthropic:") == .cloud(.anthropic, model: ""), "a provider alone means its chosen model")
    for bad in ["", "nobody:model", "auto", "Local"] { #expect(HelperChoice(setting: bad) == .same, "\(bad) means same as chat") }
    for choice in [HelperChoice.same, .local, .pcc, .cloud(.google, model: "gemini-3.8-flash")] { #expect(HelperChoice(setting: choice.setting) == choice) }
}

@Test func aHelperOffTheChatRouteGetsNoMeetingOrScreenResults() {
    let other = HelperChoice.cloud(.minimax, model: "MiniMax-M3"), chatOnA = [RouteTarget.cloud(.anthropic).name]
    for chat in [[], chatOnA] {
        #expect(other.summaryWithheld(chatOffMac: chat) == HelperChoice.screenTextTools)
    }
    #expect(HelperChoice.pcc.summaryWithheld(chatOffMac: chatOnA) == HelperChoice.screenTextTools)
    #expect(HelperChoice.screenTextTools.isSuperset(of: ["meeting_search", "brief", "screen_context", "computer"]))
}

@Test func aHelperOnTheChatsOwnOffMacTargetOrOnThisMacIsLeftAlone() {
    let sameProvider = HelperChoice.cloud(.anthropic, model: "claude-haiku-5-5")
    #expect(sameProvider.summaryWithheld(chatOffMac: [RouteTarget.cloud(.anthropic).name]).isEmpty)
    #expect(sameProvider.summaryWithheld(chatOffMac: [RouteTarget.cloud(.minimax).name, RouteTarget.cloud(.anthropic).name]).isEmpty, "a fallback target counts as the chat route")
    #expect(HelperChoice.pcc.summaryWithheld(chatOffMac: [RouteTarget.pcc.name]).isEmpty)
    for choice in [HelperChoice.same, .local] { #expect(choice.summaryWithheld(chatOffMac: []).isEmpty) }
}

@Test func aHelperModelRunsOnItsOwnTargetWhileTheChatStaysOnThisMac() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    #expect(await rig.backend(.same) == nil)
    let backend = try #require(await rig.backend(.cloud(.anthropic, model: "claude-haiku-5-5")))
    #expect(try await LanguageModelSession(model: backend.model).respond(to: "hi").content == "Helper says hi.")
    #expect(rig.seen.requests.first?.body["model"] as? String == "claude-haiku-5-5")
    #expect(backend.replyFloor == ModelRouter.cloudReplyTokens)
}

@Test func aJobThatReadsImagesNeverGoesToATargetThatCannot() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let blind = HelperChoice.cloud(.minimax, model: "MiniMax-M2.7"), sighted = HelperChoice.cloud(.minimax, model: "MiniMax-M3")
    #expect(await rig.backend(blind, images: true) == nil)
    #expect(await rig.backend(blind) != nil, "the same model takes a text job")
    #expect(await rig.backend(sighted, images: true) != nil)
    #expect(await rig.backend(.local, images: true) == nil)
    #expect(await rig.backend(.pcc, images: true) == nil)
    #expect(!rig.router.helperReadsImages(blind) && rig.router.helperReadsImages(sighted) && !rig.router.helperReadsImages(.local) && rig.router.helperReadsImages(.same))
    #expect(rig.router.helperReadsImages(.cloud(.anthropic, model: "claude-sonnet-5-5")))
}

@Test func thisMacTakesATextJobOnlyWhenAppleIntelligenceIsReady() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    #expect((await rig.backend(.local) != nil) == AppleSystemModel.status.isAvailable)
    #expect(await rig.backend(.local, images: true) == nil)
}

@Test func aHelperNeverUsesAProviderTheUserHasNotAgreedTo() async throws {
    let rig = try Rig(consent: [.anthropic])
    defer { rig.cleanUp() }
    #expect(await rig.backend(.cloud(.anthropic, model: "claude-haiku-5-5")) != nil)
    #expect(await rig.backend(.cloud(.minimax, model: "MiniMax-M3")) == nil, "a key is not consent")
    let none = try Rig(consent: [])
    defer { none.cleanUp() }
    #expect(await none.backend(.cloud(.anthropic, model: "claude-haiku-5-5")) == nil)
    #expect(await rig.backend(.pcc) == nil, "Private Cloud needs its own OK")
    let allowed = try Rig(privateCloud: true)
    defer { allowed.cleanUp() }
    #expect(await allowed.backend(.pcc) == nil, "and a Mac that cannot reach it")
}

@Test func aHelperTargetThatCannotRunLeavesTheJobToTheChatRoute() async throws {
    let choice = HelperChoice.cloud(.anthropic, model: "claude-haiku-5-5")
    let noKey = try Rig(keyed: []), offline = try Rig(online: false), down = try Rig()
    defer { for rig in [noKey, offline, down] { rig.cleanUp() } }
    #expect(await noKey.backend(choice) == nil)
    #expect(await offline.backend(choice) == nil)
    #expect(await down.backend(choice) != nil)
    down.health.fail(Hop(.cloud(.anthropic), model: "claude-haiku-5-5"), for: RouteHealth.cooldown)
    #expect(await down.backend(choice) == nil)
    #expect(await down.backend(.cloud(.anthropic, model: "")) != nil, "a provider alone uses its chosen model")
}

@Test func aFailingHelperIsMarkedDownLikeAChatTarget() async throws {
    let key = freshKey(), keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
    try keychain.save(key, for: "anthropic")
    defer { try? keychain.delete("anthropic") }
    let session = StubCloud.session(key: key) { _, _ in claudeError(401, "authentication_error", "invalid x-api-key") }
    let health = RouteHealth()
    var router = ModelRouter(preference: .local, consent: ConsentLedger([.anthropic]), health: health, keychain: keychain, session: session)
    router.online = { true }
    let backend = try #require(await router.helperBackend(.cloud(.anthropic, model: "claude-haiku-5-5"), images: false, localWindow: 8_192, localSeesImages: false))
    await #expect(throws: (any Error).self) { try await LanguageModelSession(model: backend.model).respond(to: "hi") }
    #expect(health.isDown(Hop(.cloud(.anthropic), model: "claude-haiku-5-5")))
}

@Test func theHelperSettingNeverChangesWhereTheChatRoutes() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let plan = rig.router.plan(.init(tokens: 200, images: false), localWindow: 8_192, localSeesImages: false)
    #expect(plan.targets == [.local])
    #expect(await rig.router.remoteBackend(.init(tokens: 200, images: false), localWindow: 8_192, localSeesImages: false) == nil)
}
