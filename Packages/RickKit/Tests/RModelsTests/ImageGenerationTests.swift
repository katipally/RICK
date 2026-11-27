import RHome
import Foundation
import Testing
@testable import RChat
@testable import RModels
import RTools

private let pngBase64 = "iVBORw0KGgo="
private let jpegBase64 = "/9j/4A=="

private func json(_ object: Any, status: Int = 200) -> StubCloud.Reply {
    StubCloud.Reply(status: status, chunks: [String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!])
}

private struct Rig {
    var generator: any ImageGenerating
    var seen: Seen
    var key: String
}

private func rig(_ provider: ImageProvider, model: String = "", consent: Bool = true, keyed: Bool = true, reply: @escaping @Sendable (URLRequest, [String: Any]) -> StubCloud.Reply) throws -> Rig {
    let key = "stub-" + UUID().uuidString, seen = Seen(lists: true)
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    if keyed, let cloud = provider.cloud { try keychain.save(key, for: cloud.rawValue) }
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return reply(request, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
    }
    let ledger = ConsentLedger(consent ? Set([provider.cloud].compactMap { $0 }) : [])
    return Rig(generator: ImageGenerators.make(provider: provider, model: model, consent: ledger, keychain: keychain, session: session), seen: seen, key: key)
}

@Test func openAIAsksForTheSizeOfTheAspectAndReadsBase64() async throws {
    let r = try rig(.openai, model: "gpt-image-2") { _, _ in json(["data": [["b64_json": pngBase64]]]) }
    let image = try await r.generator.generate(prompt: "a red fox", aspect: .landscape)
    let sent = try #require(r.seen.requests.first)
    #expect(sent.request.url?.absoluteString == "https://api.openai.com/v1/images/generations" && sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(r.key)")
    #expect(sent.body["model"] as? String == "gpt-image-2" && sent.body["prompt"] as? String == "a red fox" && sent.body["size"] as? String == "1536x1024" && sent.body["response_format"] == nil)
    #expect(image.mediaType == "image/png" && image.data.count == 8)
}

@Test func dallEIsAskedForBase64AndASquare() async throws {
    let r = try rig(.openai, model: "dall-e-3") { _, _ in json(["data": [["b64_json": jpegBase64]]]) }
    let image = try await r.generator.generate(prompt: "x", aspect: .portrait)
    let body = try #require(r.seen.requests.first).body
    #expect(body["response_format"] as? String == "b64_json" && body["size"] as? String == "1024x1024" && image.mediaType == "image/jpeg")
}

@Test func geminiAsksForAnImageInTheAspectAndReadsInlineData() async throws {
    let r = try rig(.google, model: "gemini-3.1-flash-image") { _, _ in
        json(["candidates": [["content": ["parts": [["text": "Here"], ["inlineData": ["mimeType": "image/png", "data": jpegBase64]]]]]]])
    }
    let image = try await r.generator.generate(prompt: "a lake", aspect: .portrait)
    let sent = try #require(r.seen.requests.first)
    let config = try #require(sent.body["generationConfig"] as? [String: Any])
    #expect(sent.request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image:generateContent")
    #expect(sent.request.value(forHTTPHeaderField: "x-goog-api-key") == r.key && sent.request.url?.query == nil)
    #expect(config["responseModalities"] as? [String] == ["IMAGE"] && (config["imageConfig"] as? [String: Any])?["aspectRatio"] as? String == "2:3")
    #expect(image.mediaType == "image/jpeg")
}

@Test func geminiSaysWhyItMadeNoPicture() async throws {
    let blocked = try rig(.google) { _, _ in json(["promptFeedback": ["blockReason": "SAFETY"]]) }
    await #expect(throws: ChatError.self) { _ = try await blocked.generator.generate(prompt: "x", aspect: .square) }
    let texty = try rig(.google) { _, _ in json(["candidates": [["finishReason": "IMAGE_SAFETY", "content": ["parts": [["text": "I can't draw that."]]]]]]) }
    do { _ = try await texty.generator.generate(prompt: "x", aspect: .square); Issue.record("expected a refusal") }
    catch let error as ChatError { #expect(error.localizedDescription.contains("IMAGE_SAFETY") && error.localizedDescription.contains("can't draw")) }
}

@Test func openRouterAsksForImageAndTextAndReadsTheDataURL() async throws {
    let r = try rig(.openrouter, model: "google/gemini-3.1-flash-image") { _, _ in
        json(["choices": [["message": ["role": "assistant", "content": "", "images": [["type": "image_url", "image_url": ["url": "data:image/png;base64,\(pngBase64)"]]]]]]])
    }
    let image = try await r.generator.generate(prompt: "a city", aspect: .square)
    let sent = try #require(r.seen.requests.first)
    #expect(sent.request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions" && sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(r.key)")
    #expect(sent.body["modalities"] as? [String] == ["image", "text"] && sent.body["stream"] as? Bool == false && (sent.body["image_config"] as? [String: Any])?["aspect_ratio"] as? String == "1:1")
    #expect(image.mediaType == "image/png")
}

@Test func openRouterRetriesAnImageOnlyModelWithoutText() async throws {
    let r = try rig(.openrouter, model: "black-forest-labs/flux") { _, body in
        (body["modalities"] as? [String])?.contains("text") == true
            ? json(["error": ["message": "No endpoints support the requested output modalities"]], status: 400)
            : json(["choices": [["message": ["images": [["image_url": ["url": "data:image/jpeg;base64,\(jpegBase64)"]]]]]]])
    }
    let image = try await r.generator.generate(prompt: "x", aspect: .square)
    #expect(r.seen.count == 2 && r.seen.requests[1].body["modalities"] as? [String] == ["image"] && image.mediaType == "image/jpeg")
}

@Test func aFailureCarriesItsStatusAndNeverTheKey() async throws {
    let r = try rig(.openai) { request, _ in json(["error": ["message": "bad key \(request.value(forHTTPHeaderField: "Authorization") ?? "")"]], status: 401) }
    do { _ = try await r.generator.generate(prompt: "x", aspect: .square); Issue.record("expected a failure") }
    catch let failure as HTTPFailure { #expect(failure.status == 401 && !failure.message.contains(r.key) && failure.message.contains("[key]")) }
}

@Test func aReplyWithoutAPictureIsAFailureNotACrash() async throws {
    let r = try rig(.openai) { _, _ in json(["data": [["b64_json": "bm90IGFuIGltYWdl"]]]) }
    await #expect(throws: HTTPFailure.self) { _ = try await r.generator.generate(prompt: "x", aspect: .square) }
}

@Test func nothingIsSentWithoutConsentOrAKey() async throws {
    for provider in [ImageProvider.openai, .google, .openrouter] {
        let noConsent = try rig(provider, consent: false) { _, _ in json([:]) }
        await #expect(throws: ChatError.self) { _ = try await noConsent.generator.generate(prompt: "x", aspect: .square) }
        let noKey = try rig(provider, keyed: false) { _, _ in json([:]) }
        await #expect(throws: ChatError.self) { _ = try await noKey.generator.generate(prompt: "x", aspect: .square) }
        #expect(noConsent.seen.count == 0 && noKey.seen.count == 0)
    }
}

@Test func anEmptyModelMeansTheProvidersDefault() async throws {
    let r = try rig(.openai) { _, _ in json(["data": [["b64_json": pngBase64]]]) }
    _ = try await r.generator.generate(prompt: "x", aspect: .square)
    #expect(r.seen.requests.first?.body["model"] as? String == ImageProvider.openai.defaultModel)
}

// MARK: Listing

private func listRig(_ provider: ImageProvider, consent: Bool = true, keyed: Bool = true, page: Any) throws -> (models: @Sendable (Bool) async -> [String], seen: Seen) {
    let key = "stub-" + UUID().uuidString, seen = Seen(lists: true)
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    if keyed, let cloud = provider.cloud { try keychain.save(key, for: cloud.rawValue) }
    let reply = json(page)
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return reply }
    let list = ImageModelList(), ledger = ConsentLedger(consent ? Set([provider.cloud].compactMap { $0 }) : [])
    return ({ online in await list.models(for: provider, consent: ledger, keychain: keychain, session: session, online: { online }) }, seen)
}

@Test func openAIListsOnlyImageModels() async throws {
    let l = try listRig(.openai, page: ["data": [["id": "gpt-5.6-sol"], ["id": "gpt-image-1"], ["id": "dall-e-3"], ["id": "text-embedding-3"], ["id": "gpt-image-2"]]])
    #expect(await l.models(true) == ["dall-e-3", "gpt-image-1", "gpt-image-2"])
}

@Test func geminiListsDrawingModelsThatTakeGenerateContent() async throws {
    let l = try listRig(.google, page: ["models": [
        ["name": "models/gemini-4-argon", "supportedGenerationMethods": ["generateContent"]],
        ["name": "models/gemini-3.1-flash-image", "supportedGenerationMethods": ["generateContent", "countTokens"]],
        ["name": "models/gemini-nano-banana-2.1", "supportedGenerationMethods": ["generateContent"]],
        ["name": "models/imagen-4.0-generate", "supportedGenerationMethods": ["predict"]]]])
    #expect(await l.models(true) == ["gemini-3.1-flash-image", "gemini-nano-banana-2.1"])
    #expect(l.seen.requests.first?.request.url?.path == "/v1beta/models")
}

@Test func openRouterListsModelsThatOutputImages() async throws {
    let l = try listRig(.openrouter, page: ["data": [
        ["id": "a/text", "architecture": ["output_modalities": ["text"]]],
        ["id": "b/both", "architecture": ["output_modalities": ["image", "text"]]],
        ["id": "c/flux", "architecture": ["output_modalities": ["image"]]],
        ["id": "d/bare"]]])
    #expect(await l.models(true) == ["b/both", "c/flux"])
}

@Test func theFallbackAnswersOfflineWithoutConsentWithoutAKeyOrOnAnEmptyList() async throws {
    let offline = try listRig(.openai, page: ["data": [["id": "gpt-image-1"]]])
    #expect(await offline.models(false) == ImageProvider.openai.models)
    let noConsent = try listRig(.google, consent: false, page: ["models": []])
    let noKey = try listRig(.openrouter, keyed: false, page: ["data": []])
    let empty = try listRig(.openai, page: ["data": [["id": "gpt-5.6-sol"]]])
    let fromNoConsent = await noConsent.models(true), fromNoKey = await noKey.models(true), fromEmpty = await empty.models(true)
    #expect(fromNoConsent == ImageProvider.google.models && fromNoKey == ImageProvider.openrouter.models && fromEmpty == ImageProvider.openai.models)
    #expect(offline.seen.count == 0 && noConsent.seen.count == 0 && noKey.seen.count == 0)
}

@Test func aListingIsRememberedAndAFailureIsNot() async throws {
    let l = try listRig(.openai, page: ["data": [["id": "gpt-image-1"]]])
    _ = await l.models(true); _ = await l.models(true)
    #expect(l.seen.count == 1)
}

// MARK: Apple

@Test func appleErrorsTellThePersonWhatToDo() {
    #expect(AppleImageGenerator.chatError(.unavailable).localizedDescription.contains("Apple Intelligence"))
    #expect(AppleImageGenerator.chatError(.notSupported).localizedDescription.contains("cannot run Image Playground"))
    #expect(AppleImageGenerator.chatError(.unsupportedLanguage).localizedDescription.contains("English"))
}

@Test func appleStylesAreTheModelsAndNeedNoConsent() {
    #expect(ImageProvider.apple.cloud == nil && ImageProvider.apple.models.contains("illustration"))
    #expect(ImageProvider.allCases.allSatisfy { !$0.models.isEmpty })
}

/// Needs Apple Intelligence on this Mac; opt in with RICK_APPLE_IMAGE_TEST=1.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_APPLE_IMAGE_TEST"] == "1")) func appleMakesAPicture() async throws {
    let image = try await AppleImageGenerator(style: "illustration").generate(prompt: "a small red kite", aspect: .square)
    #expect(image.mediaType == "image/png" && image.data.count > 1_000)
}

@Test func aCloudImageProviderIsOfferedOnlyWithAKeyAndConsent() {
    let consent = ConsentLedger([.openai])
    #expect(ImageProvider.openai.isOffered(consent: consent, keyed: [.openai]))
    #expect(!ImageProvider.openai.isOffered(consent: consent, keyed: []))
    #expect(!ImageProvider.google.isOffered(consent: consent, keyed: [.google]))
}
