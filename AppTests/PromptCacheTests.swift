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

/// Anthropic's prompt cache reads a request only as far as it matches the bytes of an earlier one, so a past turn must be sent as it was sent live, less the lines that name its moment: the time and the front app go from the message they rode once a later turn exists.
@MainActor
final class PromptCacheTests: XCTestCase {
    private func stripped(_ value: Any) -> Any {
        switch value {
        case let object as [String: Any]: object.filter { $0.key != "cache_control" }.mapValues(stripped)
        case let list as [Any]: list.map(stripped)
        default: value
        }
    }

    /// What a later turn replays of a message: its context without the lines that describe one moment, which only the turn that held them sends.
    private func replayed(_ value: Any) -> Any {
        switch value {
        case let object as [String: Any]: object.mapValues(replayed)
        case let list as [Any]: list.map(replayed)
        case let text as String where text.contains("<rick_context>"):
            text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in !["Now: ", "Front app now:", "App used before Rick", RickCore.glanceNote].contains { line.hasPrefix($0) } }
                .joined(separator: "\n").replacingOccurrences(of: "<rick_context>\n</rick_context>", with: "")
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
        try XCTSkipUnless(core.canChat, "A turn is not prepared without a usable model.")
        defer { try? core.disconnect(.anthropic) }
        URLProtocol.registerClass(AnthropicStub.self)
        defer { URLProtocol.unregisterClass(AnthropicStub.self) }
        try core.connect(.anthropic, key: "sk-ant-test-\(UUID().uuidString)")
        try core.setModelChain([ChainEntry(route: .cloud(.anthropic))])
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
            }
        }
    }

    private func run(reload: Bool = false, odd: Bool = false, voice: Bool = false) async throws {
        let (core, root) = try TurnKitTests.makeCore()
        defer { try? FileManager.default.removeItem(at: root); AnthropicStub.reset() }
        try XCTSkipUnless(core.canChat, "A turn is not prepared without a usable model.")
        defer { try? core.disconnect(.anthropic) }
        URLProtocol.registerClass(AnthropicStub.self)
        defer { URLProtocol.unregisterClass(AnthropicStub.self) }
        AnthropicStub.reset()
        try core.connect(.anthropic, key: "sk-ant-test-\(UUID().uuidString)")
        try core.setModelChain([ChainEntry(route: .cloud(.anthropic))])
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
            if odd { job.report = "  Task done:\n\n\ttabs and trailing   \r\nCRLF caf\u{E9} e\u{301} \u{1F600} \u{201C}quotes\u{201D} \u{200B}end\n  " }
            let result = await core.runner.run(job, in: opened.segmentID, recorder: nil) { _ in }
            XCTAssertNil(result.failure)
        }

        let sent = AnthropicStub.requests.filter { $0["tools"] != nil }
        XCTAssertEqual(sent.count, 4, "every turn reached the stub")
        for turn in 1..<sent.count {
            let live = try XCTUnwrap(sent[turn - 1]["messages"] as? [[String: Any]]), next = try XCTUnwrap(sent[turn]["messages"] as? [[String: Any]])
            // A reloaded chat has lost the glance picture, which is only ever held in memory, so the message that carried it may differ.
            let lost = reload && voice && turn >= 2
            if !lost { XCTAssertEqual(try bytes(Array(next.prefix(live.count))), try bytes(replayed(live)), "turn \(turn + 1) sends the previous turn differently from how it was sent") }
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
        let rules = RickCore.ruleText([.board, .computer], window: 200_000)
        let (first, second) = (try added(sent[0]), try added(sent[1]))
        XCTAssertTrue(try bytes(sent[0]["system"] as Any).contains("Computer use method."), "the large window's prompt holds the computer method")
        XCTAssertTrue(first.contains("Front app now: Mail.") && !second.contains("Front app now"), "the front app is sent when it first appears and not again while it stays")
        XCTAssertFalse(second.contains("Computer use method") || second.contains("A board panel"), "rules the prompt holds are not in the message")
        XCTAssertLessThanOrEqual(second.count, first.count + "what tea do I drink".count, "a message's context does not grow after the first")
        XCTAssertLessThan(second.count, rules.count / 4, "a trivial turn adds far less than the rules it used to carry")
    }
}
