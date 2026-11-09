import CoreGraphics
import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RCore
@testable import RModels

private let dot: CGImage = {
    let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    return context.makeImage()!
}()

private func text(_ content: String) -> Transcript.Segment { .text(.init(content: content)) }
private var image: Transcript.Segment { .attachment(.init(content: .image(.init(dot)))) }

private func request(_ segments: [Transcript.Segment]) async throws -> [String: Any] {
    let key = freshKey("sk-test-"), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: openAIText("ok")) }
    _ = try await runCloud(cloudLoop(openAIModel(session, key: key), tools: []), history: [.prompt(.init(segments: segments))])
    return try #require(seen.requests.first?.body)
}

private func anthropicContent(_ segments: [Transcript.Segment]) async throws -> [[String: Any]] {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("ok")) }
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: []), history: [.prompt(.init(segments: segments))])
    let messages = try #require(seen.requests.first?.body["messages"] as? [[String: Any]])
    return try #require(messages.first?["content"] as? [[String: Any]])
}

private func geminiParts(_ segments: [Transcript.Segment]) async throws -> [[String: Any]] {
    let key = freshKey("AIza-test-"), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: geminiText("ok")) }
    _ = try await runCloud(cloudLoop(geminiModel(session, key: key), tools: []), history: [.prompt(.init(segments: segments))])
    let contents = try #require(seen.requests.first?.body["contents"] as? [[String: Any]])
    return try #require(contents.first?["parts"] as? [[String: Any]])
}

private func kinds(_ parts: [[String: Any]]) -> [String] {
    parts.map { $0["type"] as? String ?? ($0["inlineData"] != nil ? "inline" : $0["text"] != nil ? "text" : "?") }
}

@Test func blocksKeepTypedOrderAndJoinAdjacentText() {
    let blocks = Wire.blocks([text("a"), text("b"), image, text("c"), image, image, text("d")], limits: .openAI)
    #expect(blocks.map { if case .text(let t) = $0 { t } else { "<image>" } } == ["ab", "<image>", "c", "<image>", "<image>", "d"])
}

@Test func aWhitespaceOnlyRunIsLeftOut() {
    #expect(Wire.blocks([image, text(" \n"), image], limits: .openAI).count == 2)
    #expect(Wire.blocks([text(" ")], limits: .openAI).isEmpty)
}

@Test func anthropicSendsTextImageTextImageInOrder() async throws {
    let content = try await anthropicContent([text("one"), image, text("two"), image])
    #expect(kinds(content).prefix(4) == ["text", "image", "text", "image"])
    #expect(content[0]["text"] as? String == "one" && content[2]["text"] as? String == "two")
}

@Test func anthropicJoinsAdjacentText() async throws {
    let content = try await anthropicContent([text("one "), text("two")])
    #expect(content[0]["type"] as? String == "text" && content[0]["text"] as? String == "one two")
}

@Test func geminiSendsTextImageTextImageInOrder() async throws {
    let parts = try await geminiParts([text("one"), image, text("two"), image])
    #expect(kinds(parts).prefix(4) == ["text", "inline", "text", "inline"])
    #expect(parts[0]["text"] as? String == "one" && parts[2]["text"] as? String == "two")
}

@Test func geminiJoinsAdjacentText() async throws {
    let parts = try await geminiParts([text("one "), text("two")])
    #expect(parts[0]["text"] as? String == "one two")
}

@Test func openAISendsTextImageTextImageInOrder() async throws {
    let messages = try #require(try await request([text("one"), image, text("two"), image])["messages"] as? [[String: Any]])
    let parts = try #require(messages.first { $0["role"] as? String == "user" }?["content"] as? [[String: Any]])
    #expect(kinds(parts).prefix(4) == ["text", "image_url", "text", "image_url"])
    #expect(parts[0]["text"] as? String == "one" && parts[2]["text"] as? String == "two")
}

@Test func openAIKeepsASingleTextRunAsAPlainString() async throws {
    let messages = try #require(try await request([text("one "), text("two")])["messages"] as? [[String: Any]])
    #expect(messages.first { $0["role"] as? String == "user" }?["content"] as? String == "one two")
}

// MARK: Pictures in tool results

private struct Shot: Tool {
    let name = "shot"
    let description = "Takes a screenshot."
    func call(arguments: CloudQuery) async throws -> PictureResult {
        PictureResult("Screenshot taken.", images: [ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")])
    }
}

private func secondRound(_ model: (URLSession, String) -> some LanguageModel, call: [String], reply: [String], prefix: String) async throws -> [String: Any] {
    let key = freshKey(prefix), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: seen.count == 1 ? call : reply) }
    _ = try await runCloud(cloudLoop(model(session, key), tools: [Shot()]))
    return try #require(seen.requests.last?.body)
}

private func claudeShot(_ model: @escaping (URLSession, String) -> AnthropicModel) async throws -> [[String: Any]] {
    let body = try await secondRound(model, call: claudeToolUse(id: "toolu_1", name: "shot", json: [#"{"query":"x"}"#]), reply: claudeText("ok"), prefix: "sk-test-")
    return try #require((body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
}

@Test func anthropicCarriesAToolPictureInsideTheToolResult() async throws {
    let last = try await claudeShot { claudeModel($0, key: $1) }
    let result = try #require(last.first)
    #expect(result["type"] as? String == "tool_result")
    #expect(kinds(try #require(result["content"] as? [[String: Any]])) == ["text", "image"])
}

@Test func minimaxSendsAToolPictureAfterTheResultsAndOnlyForAModelThatSeesImages() async throws {
    func minimax(_ id: String) -> (URLSession, String) -> AnthropicModel {
        { session, key in AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: id, baseURL: URL(string: "https://api.minimax.test")!, dialect: .minimax) }
    }
    let last = try await claudeShot(minimax("MiniMax-M3.1-Flash"))
    #expect(kinds(last) == ["tool_result", "image"])
    #expect(last[0]["content"] as? String == "Screenshot taken.")
    #expect(kinds(try await claudeShot(minimax("MiniMax-M2.7"))) == ["tool_result"], "a model that cannot read images gets the tool's text alone")
}

@Test func openAIFollowsToolResultsWithTheirPicturesAsAUserMessageAndDropsThemWithoutVision() async throws {
    func messages(vision: Bool) async throws -> [[String: Any]] {
        let body = try await secondRound({ session, key in OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: "gpt-test", baseURL: URL(string: "https://llm.example.test/v1")!, vision: vision) },
                                         call: openAIToolCall(id: "call_1", name: "shot", json: [#"{"query":"x"}"#]), reply: openAIText("ok"), prefix: "sk-test-")
        return try #require(body["messages"] as? [[String: Any]])
    }
    let seeing = try await messages(vision: true)
    #expect(seeing.suffix(2).map { $0["role"] as? String } == ["tool", "user"])
    #expect(seeing.last?["content"] is [[String: Any]] && kinds(seeing.last?["content"] as? [[String: Any]] ?? []).contains("image_url"))
    #expect(seeing.dropLast().last?["content"] as? String == "Screenshot taken.")
    #expect(try await messages(vision: false).last?["role"] as? String == "tool")
}

@Test func geminiNamesAToolPictureInTheFunctionResponseAndLeavesItOutForAModelThatCannotReadIt() async throws {
    func response(_ id: String) async throws -> [String: Any] {
        let body = try await secondRound({ session, key in GoogleModel(transport: CloudTransport(session: session) { key }, modelID: id) },
                                         call: geminiCall(name: "shot", args: ["query": "x"], signature: "SIG"), reply: geminiText("ok"), prefix: "AIza-test-")
        let contents = try #require(body["contents"] as? [[String: Any]])
        let part = try #require((contents.last?["parts"] as? [[String: Any]])?.first)
        return try #require(part["functionResponse"] as? [String: Any])
    }
    let seeing = try await response("gemini-3.8-flash")
    let blob = try #require((seeing["parts"] as? [[String: Any]])?.first?["inlineData"] as? [String: Any])
    #expect(blob["mimeType"] as? String == "image/png" && blob["displayName"] as? String == "image-1")
    let named = try #require(seeing["response"] as? [String: Any])
    #expect(named["result"] as? String == "Screenshot taken." && (named["image-1"] as? [String: String]) == ["$ref": "image-1"])
    let older = try await response("gemini-2.5-flash")
    #expect(older["parts"] == nil && (older["response"] as? [String: Any])?["image-1"] == nil)
    #expect(GoogleModel(transport: CloudTransport(session: .shared) { "k" }, modelID: "gemini-4-argon").capabilities.contains(.vision))
    #expect(!GoogleModel(transport: CloudTransport(session: .shared) { "k" }, modelID: "gemini-2.5-flash").capabilities.contains(.vision))
}
