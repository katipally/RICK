import CoreGraphics
import Foundation
import FoundationModels
import Testing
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
