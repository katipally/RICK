import RHome
import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import os
import Testing
@testable import RChat
@testable import RModels

private final class Activations: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { count.withLock { $0 } }
    func deferred(_ local: EchoModel) -> DeferredBackend {
        DeferredBackend(contextSize: 8_192) { [self] in count.withLock { $0 += 1 }; return localBackend(local) }
    }
}

/// A tool that leaves no trace event, like one added later without calling `trace.run`.
private final class QuietProbe: Tool, @unchecked Sendable {
    typealias Arguments = CloudQuery
    let name = "quiet"
    let description = "Does something and says nothing."
    func call(arguments: CloudQuery) async throws -> String { "done" }
}

private func route(key: String, session: URLSession, local: DeferredBackend, tools: [any Tool] = []) async throws -> (RoutedChatModel, Keychain) {
    let keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
    try keychain.save(key, for: "anthropic")
    var router = ModelRouter(chain: [ChainEntry(route: .cloud(.anthropic)), ChainEntry(route: .local)], consent: ConsentLedger([.anthropic]), health: RouteHealth(), keychain: keychain, session: session)
    router.online = { true }; router.pccReady = { false }
    let plan = router.plan(.init(tokens: 200, images: false), localWindow: 8_192, localSeesImages: false)
    let made = await RoutedChatModel.make(plan: plan, router: router, local: local) { FoundationChatModel(backend: $0, tools: tools, trace: ToolTrace()) }
    return (made.model, keychain)
}

private func drain(_ model: some ChatModel) async -> (events: [ModelStreamEvent], error: Error?) {
    var events: [ModelStreamEvent] = []
    do { for try await event in model.stream(ModelRequest(messages: [.user("hi")])) { events.append(event) } }
    catch { return (events, error) }
    return (events, nil)
}

@Test func aCloudAnswerNeverLoadsTheLocalModelAndIsRecordedAsTheCloudOne() async throws {
    let key = freshKey(), activations = Activations(), local = EchoModel()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: claudeText("Cloud says hi.")) }
    let (model, keychain) = try await route(key: key, session: session, local: activations.deferred(local))
    defer { try? keychain.delete("anthropic") }
    let result = await drain(model)
    await model.finished()
    #expect(result.error == nil && result.events.contains { $0 == .textSnapshot("Cloud says hi.") })
    #expect(activations.value == 0 && local.log.count == 0)
    #expect(model.answeredBy == .cloud(.anthropic) && model.recordedAnswer?.provider == "anthropic" && model.recordedAnswer?.model == CloudProvider.anthropic.defaultModel)
}

@Test func aFallbackLoadsTheLocalModelOnceAndIsRecordedAsTheLocalOne() async throws {
    let key = freshKey(), activations = Activations(), local = EchoModel()
    let session = StubCloud.session(key: key) { _, _ in claudeError(401, "authentication_error", "invalid x-api-key") }
    let (model, keychain) = try await route(key: key, session: session, local: activations.deferred(local))
    defer { try? keychain.delete("anthropic") }
    #expect(model.answeredBy == nil)
    let result = await drain(model)
    await model.finished()
    #expect(result.error == nil && activations.value == 1 && local.log.count == 1)
    #expect(model.answeredBy == .local && model.recordedAnswer == nil)
}

@Test func aToolThatLeavesNoTraceStillStopsAFallbackReplay() async throws {
    let key = freshKey(), seen = Seen(), activations = Activations(), local = EchoModel()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_q", name: "quiet", json: ["{}"])) : claudeError(401, "authentication_error", "invalid x-api-key")
    }
    let (model, keychain) = try await route(key: key, session: session, local: activations.deferred(local), tools: [QuietProbe()])
    defer { try? keychain.delete("anthropic") }
    let result = await drain(model)
    #expect(seen.count == 2 && result.error != nil && activations.value == 0 && local.log.count == 0)
    #expect(model.answeredBy == .cloud(.anthropic))
}

@Test func aFirstRoundFailureWithToolsOnOfferStillFallsBack() async throws {
    let key = freshKey(), activations = Activations(), local = EchoModel()
    let session = StubCloud.session(key: key) { _, _ in claudeError(401, "authentication_error", "invalid x-api-key") }
    let (model, keychain) = try await route(key: key, session: session, local: activations.deferred(local), tools: [QuietProbe()])
    defer { try? keychain.delete("anthropic") }
    let result = await drain(model)
    #expect(result.error == nil && local.log.count == 1)
}

private final class Landings: Sendable {
    private let adapted = OSAllocatedUnfairLock(initialState: [Int]())
    private let built = OSAllocatedUnfairLock(initialState: [Int]())
    private let families = OSAllocatedUnfairLock(initialState: [Bool]())
    func adapt(_ window: Int, enforces: Bool) { adapted.withLock { $0.append(window) }; families.withLock { $0.append(enforces) } }
    var adaptedFamilies: [Bool] { families.withLock { $0 } }
    func build(_ window: Int) { built.withLock { $0.append(window) } }
    var adaptedWindows: [Int] { adapted.withLock { $0 } }
    var builtWindows: [Int] { built.withLock { $0 } }
}

private func routeRecording(_ landings: Landings, key: String, session: URLSession, local: DeferredBackend) async throws -> (RoutedChatModel, Keychain) {
    let keychain = Keychain(service: "com.rick.tests.\(UUID().uuidString)")
    try keychain.save(key, for: "anthropic")
    var router = ModelRouter(chain: [ChainEntry(route: .cloud(.anthropic)), ChainEntry(route: .local)], consent: ConsentLedger([.anthropic]), health: RouteHealth(), keychain: keychain, session: session)
    router.online = { true }; router.pccReady = { false }
    let plan = router.plan(.init(tokens: 200, images: false), localWindow: 8_192, localSeesImages: false)
    let made = await RoutedChatModel.make(plan: plan, router: router, local: local, adapt: { window, enforces, request in
        landings.adapt(window, enforces: enforces)
        var shaped = request
        shaped.system = "sized for \(window)"
        return shaped
    }, build: { backend in landings.build(backend.contextSize); return FoundationChatModel(backend: backend, tools: [], trace: ToolTrace()) })
    return (made.model, keychain)
}

@Test func aFallbackIsShapedForTheWindowItLandsOnNotTheOneThatFailed() async throws {
    let key = freshKey(), landings = Landings(), activations = Activations()
    let session = StubCloud.session(key: key) { _, _ in claudeError(401, "authentication_error", "invalid x-api-key") }
    let (model, keychain) = try await routeRecording(landings, key: key, session: session, local: activations.deferred(EchoModel()))
    defer { try? keychain.delete("anthropic") }
    let result = await drain(model)
    #expect(result.error == nil)
    #expect(landings.adaptedWindows == [ModelRouter.cloudContextTokens, 8_192])
    #expect(landings.adaptedFamilies == [false, true], "Claude is told nothing extra about acting, the on-device fallback is")
    #expect(landings.builtWindows == [ModelRouter.cloudContextTokens, 8_192])
}

@Test func aCloudAnswerIsShapedOnlyForTheCloudWindow() async throws {
    let key = freshKey(), landings = Landings(), activations = Activations()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: claudeText("Cloud says hi.")) }
    let (model, keychain) = try await routeRecording(landings, key: key, session: session, local: activations.deferred(EchoModel()))
    defer { try? keychain.delete("anthropic") }
    _ = await drain(model)
    #expect(landings.adaptedWindows == [ModelRouter.cloudContextTokens] && landings.builtWindows == [ModelRouter.cloudContextTokens] && activations.value == 0)
}

// MARK: Thinking blocks bound to another conversation

private let boundMessage = "messages.2.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation. Remove the block, or set `thinking.block_binding.prefix_mismatch_behavior` to \"drop_block\"."

@Test func aThinkingBlockBoundToAnotherConversationIsRetriedOnceWithDropBlockAndKeptForLaterRounds() async throws {
    let key = freshKey(), seen = Seen(), tool = CloudProbe()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        switch seen.count {
        case 1, 3: return StubCloud.Reply(chunks: claudeToolUse(id: "toolu_\(seen.count)", name: "probe", json: [#"{"query":"alpha"}"#]))
        case 2: return claudeError(400, "invalid_request_error", boundMessage)
        default: return StubCloud.Reply(chunks: claudeText("Found alpha."))
        }
    }
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [tool], emitted))
    #expect(emitted.texts.last == "Found alpha.")
    let all = seen.requests
    #expect(all.count == 4)
    func binding(_ index: Int) -> String? { ((all[index].body["thinking"] as? [String: Any])?["block_binding"] as? [String: String])?["prefix_mismatch_behavior"] }
    #expect(binding(0) == nil && binding(1) == nil && all[0].request.value(forHTTPHeaderField: "anthropic-beta") == nil)
    #expect(binding(2) == "drop_block" && all[2].request.value(forHTTPHeaderField: "anthropic-beta") == "thinking-binding-controls-2026-08-01")
    #expect(binding(3) == "drop_block")
}

@Test func anyOtherBadRequestIsNotRetried() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return claudeError(400, "invalid_request_error", "bad field") }
    do { _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [])); Issue.record("expected a failure") } catch {}
    #expect(seen.count == 1)
}

// MARK: Rounds that may not call tools

private func claudeFactory(_ dialect: AnthropicDialect) -> (URLSession, String) -> AnthropicModel {
    { session, key in AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: dialect == .minimax ? "MiniMax-M3" : "claude-sonnet-5-5", dialect: dialect) }
}

@Test func aRoundThatMayNotCallToolsSaysSoBesideTheToolsTheHistoryStillNeeds() async throws {
    for dialect in [AnthropicDialect.anthropic, .minimax] {
        let off = try await firstBody(claudeText("ok"), allowsTools: false, claudeFactory(dialect))
        #expect(off["tool_choice"] as? [String: String] == ["type": "none"] && (off["tools"] as? [Any])?.count == 1, "\(dialect)")
        let on = try await firstBody(claudeText("ok"), claudeFactory(dialect))
        #expect(on["tool_choice"] == nil && on["tools"] != nil, "\(dialect)")
        let bare = try await firstBody(claudeText("ok"), tools: [], allowsTools: false, claudeFactory(dialect))
        #expect(bare["tool_choice"] == nil && bare["tools"] == nil, "\(dialect)")
    }
}

@Test func aServerThatRefusesToolChoiceIsAskedAgainWithoutItAndOtherBadRequestsAreNot() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["tool_choice"] != nil ? claudeError(400, "invalid_request_error", "tool_choice: Extra inputs are not permitted") : StubCloud.Reply(chunks: claudeText("ok"))
    }
    _ = try await runCloud(toollessLoop(claudeModel(session, key: key), tools: [CloudProbe()]))
    #expect(seen.requests.map { $0.body["tool_choice"] != nil } == [true, false] && seen.requests[1].body["tools"] != nil)
    let badKey = freshKey(), badSeen = Seen()
    let bad = StubCloud.session(key: badKey) { request, body in badSeen.add(request, body); return claudeError(400, "invalid_request_error", "bad field") }
    do { _ = try await runCloud(toollessLoop(claudeModel(bad, key: badKey), tools: [CloudProbe()])); Issue.record("expected a failure") } catch {}
    #expect(badSeen.count == 1)
}

// MARK: Images

private func picture(_ width: Int, _ height: Int, noisy: Bool, alpha: Bool = false) -> CGImage {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    var seed: UInt64 = 42
    for index in 0..<width * height {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        let value = noisy ? UInt8(truncatingIfNeeded: seed >> 33) : UInt8((index % width) * 255 / max(width, 1))
        pixels[index * 4] = value; pixels[index * 4 + 1] = noisy ? UInt8(truncatingIfNeeded: seed >> 41) : 90; pixels[index * 4 + 2] = 160; pixels[index * 4 + 3] = alpha ? 128 : 255
    }
    let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return context.makeImage()!
}

private func size(of image: WireImage) throws -> (width: Int, height: Int, bytes: Int) {
    let data = try #require(Data(base64Encoded: image.base64))
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    return (properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0, data.count)
}

@Test func anImageWithinTheLimitsIsSentAsItIs() throws {
    let image = try #require(CloudImage.encode(picture(300, 200, noisy: false), limits: ImageLimits(longEdge: 400, bytes: 1_000_000)))
    let shape = try size(of: image)
    #expect(image.mediaType == "image/png" && shape.width == 300 && shape.height == 200)
}

@Test func anImageLongerThanTheProviderTakesIsScaledDownKeepingItsShape() throws {
    let image = try #require(CloudImage.encode(picture(1600, 800, noisy: false), limits: ImageLimits(longEdge: 400, bytes: 1_000_000)))
    let shape = try size(of: image)
    #expect(shape.width == 400 && shape.height == 200)
}

@Test func anImageOverTheByteLimitFallsToJpegThenShrinksUntilItFits() throws {
    let limit = 30_000
    let image = try #require(CloudImage.encode(picture(1200, 900, noisy: true), limits: ImageLimits(longEdge: 2_576, bytes: limit)))
    let shape = try size(of: image)
    #expect(image.mediaType == "image/jpeg" && shape.bytes <= limit && max(shape.width, shape.height) < 1200)
}

@Test func aTransparentPictureIsFlattenedOnWhiteWhenItGoesToJpeg() throws {
    let image = try #require(CloudImage.encode(picture(600, 600, noisy: true, alpha: true), limits: ImageLimits(longEdge: 600, bytes: 40_000)))
    #expect(image.mediaType == "image/jpeg")
}

@Test func anImageThatCannotFitAtAnySizeIsLeftOutInsteadOfSentBroken() {
    #expect(CloudImage.encode(picture(300, 300, noisy: true), limits: ImageLimits(longEdge: 300, bytes: 10)) == nil)
}

@Test func theGoogleShareShrinksWithTheNumberOfImagesAndNeverReachesZero() {
    #expect(ImageLimits.google(images: 1).bytes == 14_000_000 && ImageLimits.google(images: 7).bytes == 2_000_000)
    #expect(ImageLimits.google(images: 0).bytes == 14_000_000 && ImageLimits.google(images: 1_000_000).bytes == 14)
}

@Test func theRecordedModelNamesWhatARemoteTargetIsAndNothingForTheLocalOne() {
    let router = ModelRouter(preference: .auto, consent: ConsentLedger(), health: RouteHealth(), models: ["anthropic": "claude-haiku-5-5"], hasKey: { _ in false })
    #expect(router.recorded(.cloud(.anthropic))?.model == "claude-haiku-5-5" && router.recorded(.cloud(.anthropic))?.provider == "anthropic")
    #expect(router.recorded(.cloud(.google))?.model == CloudProvider.google.defaultModel)
    #expect(router.recorded(.pcc)?.provider == "apple-pcc" && router.recorded(.local) == nil)
}

@Test func theToolListIsSizedForTheWindowOfTheFirstTarget() async {
    let router = ModelRouter(preference: .local, consent: ConsentLedger(), health: RouteHealth(), hasKey: { _ in false })
    #expect(await router.window(of: .local, local: 4_096) == 4_096)
    #expect(await router.window(of: .cloud(.anthropic), local: 4_096) == ModelRouter.cloudContextTokens)
}

@Test func privateCloudComputeIsUnavailableWithoutItsEntitlement() async {
    guard !ModelRouter.pccEntitled else { return }
    var router = ModelRouter(chain: [ChainEntry(route: .pcc), ChainEntry(route: .local)], consent: ConsentLedger(), health: RouteHealth(), hasKey: { _ in false })
    router.online = { true }
    #expect(!router.pccReady())
    #expect(ModelRouter.pccNote.contains("entitlement"))
    #expect(await router.window(of: .pcc, local: 4_096) == 4_096)
    let plan = router.plan(.init(tokens: 200, images: false), localWindow: 8_192, localSeesImages: false)
    #expect(plan.targets == [.local] && plan.notice.contains("not available on this Mac"))
}
