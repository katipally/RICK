import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RModels

@Generable private struct ReplayQuery { var query: String }

/// Answers `a` with a long result and anything else with a short one.
private final class ReplayProbe: Tool, @unchecked Sendable {
    typealias Arguments = ReplayQuery
    let name = "probe"
    let description = "Looks something up."
    static let long = String(repeating: "a line of output that is longer than the four kilobytes a step keeps\n", count: 140)
    func call(arguments: ReplayQuery) async throws -> String { arguments.query == "a" ? Self.long : "short" }
}

private func claudeRound(thinking: String, signature: String, text: String? = nil, calls: [(id: String, name: String, json: String)] = []) -> [String] {
    var events: [[String: Any]] = [
        ["type": "message_start", "message": ["usage": ["input_tokens": 10]]],
        ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": thinking]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": signature]],
        ["type": "content_block_stop", "index": 0],
    ]
    var index = 1
    if let text {
        events += [["type": "content_block_start", "index": index, "content_block": ["type": "text", "text": ""]],
                   ["type": "content_block_delta", "index": index, "delta": ["type": "text_delta", "text": text]],
                   ["type": "content_block_stop", "index": index]]
        index += 1
    }
    for call in calls {
        events += [["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": call.id, "name": call.name, "input": [String: String]()]],
                   ["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": call.json]],
                   ["type": "content_block_stop", "index": index]]
        index += 1
    }
    events.append(["type": "message_delta", "delta": ["stop_reason": calls.isEmpty ? "end_turn" : "tool_use"], "usage": ["output_tokens": 20]])
    return sse(events)
}

private func stripped(_ value: Any) -> Any {
    switch value {
    case let object as [String: Any]: object.filter { $0.key != "cache_control" }.mapValues(stripped)
    case let list as [Any]: list.map(stripped)
    default: value
    }
}

private func bytes(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: stripped(value), options: [.sortedKeys, .fragmentsAllowed]) }

/// One turn through the real loop, engine and request builder: the reply as the app would save it, and the stub's view of every request.
private struct Conversation {
    let seen: Seen
    let chat: FoundationChatModel
    init(script: [[String]], tools: [any Tool] = [ReplayProbe()]) {
        let key = freshKey(), seen = Seen()
        self.seen = seen
        let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: script[min(seen.count - 1, script.count - 1)]) }
        var backend = LocalBackend(model: claudeModel(session, key: key, ttl: .hour), contextSize: 200_000, tokenCount: { _, _ in 0 })
        backend.provider = "Anthropic"
        chat = FoundationChatModel(backend: backend, tools: tools, trace: ToolTrace())
    }

    func run(_ messages: [NeutralMessage], context: String) async -> Reply {
        let engine = ChatEngine(model: chat)
        var reply = Reply()
        for await event in engine.run(ModelRequest(system: "You are Rick.", messages: messages, maxTokens: 4096, turnContext: context)) { reply.apply(event) }
        reply.finish(.complete)
        reply.attach(engine.takeReplay())
        return reply
    }

    /// The assistant message as the next turn reads it after the database: encoded and decoded.
    static func saved(_ reply: Reply) throws -> NeutralMessage {
        NeutralMessage(role: .assistant, content: try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode(reply.blocks)))
    }
}

private let firstWords = "Look up a and b"
private let firstContext = "Now: Sunday 10:00.\nFront app now: Mail."
private let secondContext = "Now: Sunday 10:05."

private func twoTurns() async throws -> Conversation {
    let conversation = Conversation(script: [
        claudeRound(thinking: "I need both.", signature: "SIG1", text: "Checking both.", calls: [("toolu_01A", "probe", #"{"query":"a"}"#), ("toolu_01B", "probe", #"{"query":"b"}"#)]),
        claudeRound(thinking: "Now answer.", signature: "SIG2", text: "Both are done."),
        claudeRound(thinking: "Next.", signature: "SIG3", text: "Second answer."),
    ])
    var first = NeutralMessage.user(firstWords)
    let reply = await conversation.run([first], context: firstContext)
    first.context = firstContext
    _ = await conversation.run([first, try Conversation.saved(reply), .user("Thanks, now c")], context: secondContext)
    return conversation
}

private let screenshot = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")

/// A tool whose result is a window state with a screenshot, which is what the computer tool answers.
private final class ShotProbe: Tool, @unchecked Sendable {
    typealias Arguments = ReplayQuery
    let name = "probe"
    let description = "Looks at a window."
    func call(arguments: ReplayQuery) async throws -> PictureResult { PictureResult("window state", images: [screenshot]) }
}

@Suite(.serialized) struct ReplayEqualityTests {
    @Test func aPastTurnIsReplayedAsTheBytesItWasSentLive() async throws {
        let conversation = try await twoTurns()
        let requests = conversation.seen.requests
        try #require(requests.count == 3)
        let live = try #require(requests[1].body["messages"] as? [[String: Any]]), next = try #require(requests[2].body["messages"] as? [[String: Any]])
        #expect(live.count == 3 && next.count == 5)
        #expect(try bytes(Array(next.prefix(live.count))) == bytes(live), "What the second turn sends for the first one differs from what the first turn sent")
        #expect(try bytes(requests[2].body["tools"] as Any) == bytes(requests[1].body["tools"] as Any))
        #expect(try bytes(requests[2].body["system"] as Any) == bytes(requests[1].body["system"] as Any))

        let calls = try #require(next[1]["content"] as? [[String: Any]])
        #expect(calls.map { $0["type"] as? String } == ["thinking", "text", "tool_use", "tool_use"], "Parallel calls stay in one assistant message after the thinking and the words")
        #expect(calls.compactMap { $0["id"] as? String } == ["toolu_01A", "toolu_01B"], "The provider's call ids are kept")
        #expect(calls[0]["signature"] as? String == "SIG1")
        let results = try #require(next[2]["content"] as? [[String: Any]])
        #expect(results.compactMap { $0["tool_use_id"] as? String } == ["toolu_01A", "toolu_01B"])
        #expect(results[0]["content"] as? String == ReplayProbe.long, "A long result is replayed whole, not cut to what a step keeps")
        let context = try #require(((next[0]["content"] as? [[String: Any]])?.first?["text"]) as? String)
        #expect(context.contains(firstContext), "The first message keeps the context it was sent with")
        let answer = try #require(next[3]["content"] as? [[String: Any]])
        #expect(answer.map { $0["type"] as? String } == ["thinking", "text"] && answer[0]["signature"] as? String == "SIG2")
    }

    @Test func theLastMessageThePreviousTurnSentIsMarkedForAnHourAheadOfTheShorterMarks() async throws {
        let conversation = try await twoTurns()
        let body = try #require(conversation.seen.requests.last).body
        var marks: [(place: String, ttl: String?)] = []
        func note(_ place: String, _ block: [String: Any]?) { if let mark = block?["cache_control"] as? [String: String] { marks.append((place, mark["ttl"])) } }
        note("tools", (body["tools"] as? [[String: Any]])?.last)
        note("system", (body["system"] as? [[String: Any]])?.last)
        for (index, message) in (body["messages"] as? [[String: Any]] ?? []).enumerated() { note("message \(index)", (message["content"] as? [[String: Any]])?.last) }
        #expect(marks.count <= 4)
        #expect(marks.map(\.place) == ["tools", "system", "message 2", "message 4"], "\(marks)")
        let requests = conversation.seen.requests, live = try #require(requests[1].body["messages"] as? [[String: Any]]), next = try #require(body["messages"] as? [[String: Any]])
        #expect(try bytes(next[live.count - 1]) == bytes(live[live.count - 1]), "The 1h mark sits on the block the previous request ended on, which is already cached; a mark on the reply after it is a miss that discards the earlier hits")
        #expect(marks.map(\.ttl) == ["1h", "1h", "1h", nil], "A longer lifetime always comes before a shorter one")
    }

    @Test func aToolResultWithAScreenshotIsReplayedAsTheSameBlocksItWasSentLive() async throws {
        let conversation = Conversation(script: [
            claudeRound(thinking: "Look.", signature: "SIG1", calls: [("toolu_01A", "probe", #"{"query":"a"}"#)]),
            claudeRound(thinking: "Now answer.", signature: "SIG2", text: "It is open."),
            claudeRound(thinking: "Next.", signature: "SIG3", text: "Second answer."),
        ], tools: [ShotProbe()])
        var first = NeutralMessage.user("Look at the window")
        let reply = await conversation.run([first], context: firstContext)
        first.context = firstContext
        let replay = try #require(reply.replay)
        #expect(replay.pictures == [screenshot], "The record keeps the screenshot, not a note about it")
        _ = await conversation.run([first, try Conversation.saved(reply), .user("Thanks")], context: secondContext)

        let requests = conversation.seen.requests
        try #require(requests.count == 3)
        let live = try #require(requests[1].body["messages"] as? [[String: Any]]), next = try #require(requests[2].body["messages"] as? [[String: Any]])
        #expect(try bytes(Array(next.prefix(live.count))) == bytes(live), "The replay sends the screenshot block it sent the first time")
        let result = try #require((next[2]["content"] as? [[String: Any]])?.first), blocks = try #require(result["content"] as? [[String: Any]])
        #expect(blocks.map { $0["type"] as? String } == ["text", "image"])
        #expect((blocks[1]["source"] as? [String: Any])?["media_type"] as? String != nil)
    }
}
