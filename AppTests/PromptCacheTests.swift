@testable import Rick
import Foundation
import RChat
import REngine
import RModels
import RStore
import XCTest
import os

/// Answers every Anthropic request from this process and keeps the bodies of the Messages requests, so a test can compare what one turn sent with what the next turn sends.
private final class AnthropicStub: URLProtocol, @unchecked Sendable {
    private static let bodies = OSAllocatedUnfairLock(initialState: [Data]())
    static var requests: [[String: Any]] { bodies.withLock { $0 }.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }
    static func reset() { bodies.withLock { $0 = [] } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "api.anthropic.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var read = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; read.append(buffer, count: count) }
            stream.close()
        }
        let body = read
        let isMessages = request.url?.path.hasSuffix("/messages") == true && request.httpMethod == "POST"
        if isMessages { Self.bodies.withLock { $0.append(body) } }
        let answer = isMessages ? Self.stream(round: Self.bodies.withLock { $0.count }) : #"{"data":[]}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["content-type": isMessages ? "text/event-stream" : "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private static func stream(round: Int) -> String {
        let events: [[String: Any]] = [
            ["type": "message_start", "message": ["usage": ["input_tokens": 10]]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Thought \(round)."]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "SIG\(round)"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "Answer \(round)."]],
            ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 5]],
            ["type": "message_stop"],
        ]
        return events.map { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n\n" }.joined()
    }
}

/// Anthropic's prompt cache reads a request only as far as it matches the bytes of an earlier one, so a past turn must be sent exactly as it was sent live, context included.
@MainActor
final class PromptCacheTests: XCTestCase {
    private func stripped(_ value: Any) -> Any {
        switch value {
        case let object as [String: Any]: object.filter { $0.key != "cache_control" }.mapValues(stripped)
        case let list as [Any]: list.map(stripped)
        default: value
        }
    }

    private func bytes(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: stripped(value), options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self)
    }

    func testEveryTurnOfAChatSendsTheWholePreviousRequestAsItsOwnPrefix() async throws { try await run() }

    func testOddWhitespaceAndUnicodeAreReplayedAsItWasSent() async throws { try await run(odd: true) }

    /// A fact saved after the conversation began must not change the prompt of a conversation read back from the store: its first memory block is kept with it.
    func testAChatReadBackFromTheStoreIsReplayedAsItWasSent() async throws { try await run(reload: true) }

    /// A spoken turn with a glance keeps the prompt and tools of a typed one, and the next turn sends the glance it was given.
    func testSpokenTurnsWithAGlanceKeepTheCachedPrefix() async throws { try await run(voice: true) }

    /// The glance picture is not stored, so a reloaded chat cannot send it again: only the turn that held it is allowed to differ, and the prompt and tools still match.
    func testAReloadedChatKeepsPromptAndToolsAfterAGlanceTurn() async throws { try await run(reload: true, voice: true) }

    /// A greeting on a spoken or typed notch turn reads no screen: no picture rides it and no front-window line. A question about the window gets both.
    func testAGreetingAttachesNoPictureOrFrontLineButAWindowQuestionDoes() async throws {
        let (core, root) = try TurnKitTests.makeCore()
        defer { try? FileManager.default.removeItem(at: root); AnthropicStub.reset() }
        defer { try? core.disconnect(.anthropic) }
        URLProtocol.registerClass(AnthropicStub.self)
        defer { URLProtocol.unregisterClass(AnthropicStub.self) }
        try core.connect(.anthropic, key: "sk-ant-test-\(UUID().uuidString)")
        try core.setModel(.cloud(.anthropic, id: "claude-sonnet-5-5"))
        try XCTSkipUnless(core.canChat, "A turn is not prepared without a usable model.")
        try core.setFrontContext(true)
        for source in [TurnSource.voice, .notch] {
            for (words, reads) in [("hi", false), ("what is in this window", true)] {
                var job = TurnJob(taskID: nil, source: source, prompt: words, userWords: words)
                job.front = "Front app now: Mail."
                job.glance = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
                let prepared = try await core.prepareTurn(job)
                let pictured = prepared.request.messages.last?.content.contains { if case .image = $0 { true } else { false } } == true
                XCTAssertEqual(pictured, reads, "\(source) \(words): picture")
                XCTAssertEqual(prepared.context.contains("Front app now"), reads, "\(source) \(words): front line")
                XCTAssertEqual(prepared.request.turnContext.contains(RickCore.glanceNote), reads, "\(source) \(words): picture note")
                XCTAssertEqual(prepared.request.turnContext.contains(TurnContext.showTellNote), reads, "\(source) \(words): pointing note")
                XCTAssertFalse(prepared.request.system.contains(TurnContext.showTellNote), "the cached system text never carries it")
                XCTAssertEqual(prepared.request.turnContext.contains(RickCore.dictatedNote), source == .voice, "\(source) \(words): dictation note")
                XCTAssertFalse(prepared.request.system.contains(RickCore.dictatedNote), "the system text never carries it")
            }
        }
    }

    /// A spoken turn reads the screen on the same rule as a typed one: "what's that error" gets the picture and the controls list, "what's 15% of 80" neither, and a tour of the screen always.
    func testASpokenTurnReadsTheScreenOnTheSameRuleAsATypedOne() async throws {
        let (core, root) = try TurnKitTests.makeCore()
        defer { try? FileManager.default.removeItem(at: root); AnthropicStub.reset() }
        defer { try? core.disconnect(.anthropic) }
        URLProtocol.registerClass(AnthropicStub.self)
        defer { URLProtocol.unregisterClass(AnthropicStub.self) }
        try core.connect(.anthropic, key: "sk-ant-test-\(UUID().uuidString)")
        try core.setModel(.cloud(.anthropic, id: "claude-sonnet-5-5"))
        try XCTSkipUnless(core.canChat, "A turn is not prepared without a usable model.")
        try core.setFrontContext(true)
        for (words, explain, reads) in [("what's that error", false, true), ("what's 15% of 80", false, false), ("hi", true, true)] {
            var job = TurnJob(taskID: nil, source: .voice, prompt: words, userWords: words)
            job.explain = explain
            job.front = "Front app now: Xcode."
            job.glanceControls = "1 | \"Build\" | button | 40,20"
            job.glance = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
            let context = try await core.prepareTurn(job).request.turnContext
            XCTAssertEqual(context.contains(TurnContext.controlsHeader), reads, "\(words): controls")
            XCTAssertEqual(context.contains(TurnContext.explainNote), explain, "\(words): explain note")
            XCTAssertEqual(context.contains(RickCore.glanceNote), reads, "\(words): picture note")
        }
    }

    private func run(reload: Bool = false, odd: Bool = false, voice: Bool = false) async throws {
        let (core, root) = try TurnKitTests.makeCore()
        defer { try? FileManager.default.removeItem(at: root); AnthropicStub.reset() }
        defer { try? core.disconnect(.anthropic) }
        URLProtocol.registerClass(AnthropicStub.self)
        defer { URLProtocol.unregisterClass(AnthropicStub.self) }
        AnthropicStub.reset()
        try core.connect(.anthropic, key: "sk-ant-test-\(UUID().uuidString)")
        try core.setModel(.cloud(.anthropic, id: "claude-sonnet-5-5"))
        try XCTSkipUnless(core.canChat, "A turn is not prepared without a usable model.")
        try core.setFrontContext(true)
        core.runner.attach(SessionManager(database: core.database))
        for fact in ["The user drinks green tea.", "The user cat is named Pixel.", "The user lives in Lisbon."] { _ = try await core.toolSystem.memory?.remember(fact, source: "remember " + fact) }

        var segment: String?
        for words in odd ? ["  hello  there \n", "and the weather\n\n", "thanks\u{301} \u{1F600}", "one more  "] : ["what is this window", "what tea do I drink", "tell me about my cat Pixel", "one more"] {
            if reload, let segment {
                core.runner.forget(segment)
                _ = try await core.toolSystem.memory?.remember("The user plays chess on \(words.count) boards.", source: "remember chess \(words)")
            }
            let spoken = voice && segment != nil
            let source: TurnSource = spoken ? .voice : .notch
            let opened = try await core.runner.open(segment.map(TurnRunner.Target.existing) ?? .new, content: [.text(words)], source: source)
            segment = opened.segmentID
            var job = TurnJob(taskID: nil, source: source, prompt: words, userWords: words)
            job.front = "Front app now: Mail."
            if spoken { job.glance = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==") }
            let result = await core.runner.run(job, in: opened.segmentID, recorder: nil) { _ in }
            XCTAssertNil(result.failure)
        }

        let sent = AnthropicStub.requests.filter { $0["tools"] != nil }
        XCTAssertEqual(sent.count, 4, "every turn reached the stub")
        for turn in 1..<sent.count {
            let live = try XCTUnwrap(sent[turn - 1]["messages"] as? [[String: Any]]), next = try XCTUnwrap(sent[turn]["messages"] as? [[String: Any]])
            // A reloaded chat has lost the glance picture, which is only ever held in memory, so the message that carried it may differ.
            let lost = reload && voice && turn >= 2
            if !lost { XCTAssertEqual(try bytes(Array(next.prefix(live.count))), try bytes(live), "turn \(turn + 1) sends the previous turn differently from how it was sent") }
            let hour = next.indices.filter { index in (next[index]["content"] as? [[String: Any]])?.contains { ($0["cache_control"] as? [String: String])?["ttl"] == "1h" } == true }
            if !lost { XCTAssertEqual(hour, [live.count - 1], "the 1h mark belongs on the block the previous request ended on, which the cache already holds") }
            XCTAssertEqual(try bytes(sent[turn]["system"] as Any), try bytes(sent[turn - 1]["system"] as Any))
            XCTAssertEqual(try bytes(sent[turn]["tools"] as Any), try bytes(sent[turn - 1]["tools"] as Any))
        }
        if reload || odd || voice { return }

        // What a message adds on top of the cached prefix is its words and its context. The rule blocks that live in the prompt (the computer method, the board) must not ride along again, and a line that did not change (the front app) is sent once.
        func added(_ request: [String: Any]) throws -> String {
            let last = try XCTUnwrap((request["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
            return last.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        let (first, second) = (try added(sent[0]), try added(sent[1]))
        XCTAssertTrue(try bytes(sent[0]["system"] as Any).contains("Routing:"), "the prompt holds the routing rules")
        XCTAssertTrue(first.contains("Front app now: Mail.") && !second.contains("Front app now"), "the front app is sent when it first appears and not again while it stays")
        XCTAssertFalse(second.contains("Routing:") || second.contains("A board panel"), "rules the prompt holds are not in the message")
        XCTAssertLessThanOrEqual(second.count, first.count + "what tea do I drink".count, "a message's context does not grow after the first")
        XCTAssertLessThan(second.count, SystemPrompt.stable.count / 4, "a trivial turn adds far less than the rules the prompt holds")
    }
}
