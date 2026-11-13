import RHome
import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RModels

private struct Setup {
    let router: ModelRouter
    let health: RouteHealth
    let keychain: Keychain

    init(_ preference: RoutePreference = .cloud(.anthropic), key: String?, consent: Bool = true, online: Bool = true, fallback: Bool = true, session: URLSession = .shared) throws {
        keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
        if let key { try keychain.save(key, for: "anthropic") }
        health = RouteHealth()
        var router = ModelRouter(chain: [ChainEntry(route: preference)] + (fallback ? [ChainEntry(route: .local)] : []), consent: ConsentLedger(consent ? [.anthropic] : []), health: health, keychain: keychain, session: session)
        router.online = { online }; router.pccReady = { false }; router.localAvailable = { false }
        self.router = router
    }

    func remote(tokens: Int = 200, images: Bool = false) async -> LocalBackend? {
        await router.remoteBackend(.init(tokens: tokens, images: images), localWindow: 8_192, localSeesImages: false)
    }
}

private func ask(_ backend: LocalBackend) async throws -> String {
    try await LanguageModelSession(model: backend.model).respond(to: "hi").content
}

@Test func aCloudRouteWithKeyAndConsentSendsSubAgentsToTheCloudModel() async throws {
    let key = freshKey()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: claudeText("Cloud says hi.")) }
    let setup = try Setup(key: key, session: session)
    defer { try? setup.keychain.delete("anthropic") }
    let backend = try #require(await setup.remote())
    #expect(try await ask(backend) == "Cloud says hi.")
    #expect(backend.contextSize == ModelRouter.cloudContextTokens && backend.supportsImages)
    #expect(backend.modelStall == ModelRouter.cloudKeepAliveStall, "Anthropic pings throughout, so silence is a stall sooner")
}

@Test func aSubAgentReplyCapIsRaisedForAModelThatThinks() async throws {
    let setup = try Setup(key: freshKey())
    defer { try? setup.keychain.delete("anthropic") }
    let backend = try #require(await setup.remote())
    #expect(backend.options(maximumResponseTokens: 256).maximumResponseTokens == ModelRouter.cloudReplyTokens)
    #expect(localBackend().options(maximumResponseTokens: 256).maximumResponseTokens == 256)
}

@Test func subAgentsStayOnDeviceWhenTheChatWouldBeSkippedOffCloud() async throws {
    let key = freshKey()
    let noConsent = try Setup(key: key, consent: false), noKey = try Setup(key: nil), offline = try Setup(key: key, online: false)
    defer { for setup in [noConsent, noKey, offline] { try? setup.keychain.delete("anthropic") } }
    #expect(await noConsent.remote() == nil)
    #expect(await noKey.remote() == nil)
    #expect(await offline.remote() == nil)
    let down = try Setup(key: key)
    defer { try? down.keychain.delete("anthropic") }
    down.health.fail(.cloud(.anthropic), for: RouteHealth.cooldown)
    #expect(await down.remote() == nil)
    down.health.reset(.cloud(.anthropic))
    #expect(await down.remote() != nil)
}

@Test func aLocalRouteNeverLeavesTheMac() async throws {
    let setup = try Setup(.local, key: freshKey())
    defer { try? setup.keychain.delete("anthropic") }
    #expect(await setup.remote() == nil)
}

@Test func autoSendsSubAgentsToTheFirstProviderTheChatWouldUse() async throws {
    let setup = try Setup(.auto, key: freshKey())
    defer { try? setup.keychain.delete("anthropic") }
    #expect(await setup.remote(tokens: 200) != nil)
    #expect(await setup.remote(tokens: 200, images: true) != nil)
}

@Test func aRejectedKeyOnASubAgentCallTakesTheCloudOutOfTheRouteUntilItChanges() async throws {
    let key = freshKey()
    let session = StubCloud.session(key: key) { _, _ in claudeError(401, "authentication_error", "invalid x-api-key") }
    let setup = try Setup(key: key, session: session)
    defer { try? setup.keychain.delete("anthropic") }
    let backend = try #require(await setup.remote())
    await #expect(throws: (any Error).self) { try await ask(backend) }
    #expect(setup.health.isDown(.cloud(.anthropic)))
    #expect(await setup.remote() == nil)
}

@Test func aRateLimitedSubAgentCallMarksTheCloudDownForNow() async throws {
    let key = freshKey()
    let session = StubCloud.session(key: key) { _, _ in claudeError(429, "rate_limit_error", "slow down") }
    let setup = try Setup(key: key, session: session)
    defer { try? setup.keychain.delete("anthropic") }
    let backend = try #require(await setup.remote())
    await #expect(throws: (any Error).self) { try await ask(backend) }
    #expect(setup.health.isDown(.cloud(.anthropic)))
}

@Test func aChainWithoutThisMacMakesASubAgentRefuseInsteadOfRunningOnIt() async throws {
    let key = freshKey()
    let noKey = try Setup(key: nil, fallback: false), offline = try Setup(key: key, online: false, fallback: false)
    defer { for setup in [noKey, offline] { try? setup.keychain.delete("anthropic") } }
    for setup in [noKey, offline] {
        let backend = try #require(await setup.remote())
        do { _ = try await ask(backend); Issue.record("the sub-agent ran") }
        catch { #expect((error as? ChatError)?.errorDescription?.contains(ModelRouter.addLocalNote) == true) }
    }
    let local = try Setup(.local, key: nil, fallback: false)
    defer { try? local.keychain.delete("anthropic") }
    #expect(await local.remote() == nil, "a route that is this Mac stays there")
}
