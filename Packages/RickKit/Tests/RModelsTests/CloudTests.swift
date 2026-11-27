import Foundation
import FoundationModels
import RHome
import RTestSupport
import Testing
@testable import RChat
@testable import RModels

// MARK: Request and stream shapes

@Test func claudeStreamsThinkingAndAToolCallThroughTheLoopAndReplaysThemNextRound() async throws {
    let key = freshKey(), seen = Seen(), tool = CloudProbe()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_1", name: "probe", json: [#"{"que"#, #"ry":"alpha"}"#])) : StubCloud.Reply(chunks: claudeText("Found alpha."))
    }
    let emitted = CloudEmitted()
    let outcome = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [tool], emitted))
    #expect(tool.ran == ["alpha"])
    #expect(emitted.texts.last == "Found alpha.")
    #expect(outcome.outputTokens == 5)
    let first = try #require(seen.requests.first), second = seen.requests[1].body
    #expect(first.request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
    #expect(first.request.value(forHTTPHeaderField: "x-api-key") == key)
    #expect(first.request.url?.absoluteString.contains(key) == false)
    #expect(first.body["temperature"] == nil && first.body["top_p"] == nil && first.body["top_k"] == nil)
    #expect((first.body["thinking"] as? [String: String])?["type"] == "adaptive")
    #expect(first.body["model"] as? String == "claude-sonnet-5-5" && first.body["stream"] as? Bool == true)
    #expect((first.body["tools"] as? [[String: Any]])?.first?["name"] as? String == "probe")
    let messages = try #require(second["messages"] as? [[String: Any]])
    #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user"])
    let assistant = try #require(messages[1]["content"] as? [[String: Any]])
    #expect(assistant.map { $0["type"] as? String } == ["thinking", "tool_use"])
    #expect(assistant[0]["signature"] as? String == "SIG1")
    #expect((assistant[1]["input"] as? [String: String]) == ["query": "alpha"])
    let result = try #require((messages[2]["content"] as? [[String: Any]])?.first)
    #expect(result["type"] as? String == "tool_result" && result["tool_use_id"] as? String == "toolu_1" && result["content"] as? String == "RESULT:alpha")
}

@Test func aToolCallWithNoArgumentsGoesThroughAsAnEmptyObject() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_9", name: "probe", json: [""])) : StubCloud.Reply(chunks: claudeText("ok"))
    }
    _ = try? await runCloud(cloudLoop(claudeModel(session, key: key), tools: [CloudProbe()]))
    let messages = try #require(seen.requests.last?.body["messages"] as? [[String: Any]])
    #expect(((messages[1]["content"] as? [[String: Any]])?.last?["input"] as? [String: Any])?.isEmpty == true)
}

@Test func geminiStreamsAFunctionCallAndSendsItsThoughtSignatureBack() async throws {
    let key = freshKey("AIzaTest"), seen = Seen(), tool = CloudProbe()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: geminiCall(name: "probe", args: ["query": "beta"], signature: "SIGG")) : StubCloud.Reply(chunks: geminiText("Found beta."))
    }
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(geminiModel(session, key: key), tools: [tool], emitted))
    #expect(tool.ran == ["beta"] && emitted.texts.last == "Found beta.")
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString.contains(key) == false)
    #expect(first.request.url?.path.hasSuffix("models/gemini-4-argon:streamGenerateContent") == true && first.request.url?.query == "alt=sse")
    #expect(first.request.value(forHTTPHeaderField: "x-goog-api-key") == key)
    let contents = try #require(seen.requests[1].body["contents"] as? [[String: Any]])
    #expect(contents.map { $0["role"] as? String } == ["user", "model", "user"])
    let call = try #require((contents[1]["parts"] as? [[String: Any]])?.first)
    #expect(call["thoughtSignature"] as? String == "SIGG" && (call["functionCall"] as? [String: Any])?["name"] as? String == "probe")
    let response = try #require(((contents[2]["parts"] as? [[String: Any]])?.first?["functionResponse"]) as? [String: Any])
    #expect(response["name"] as? String == "probe" && (response["response"] as? [String: String])?["result"] == "RESULT:beta")
}

@Test func theToolSchemasReachBothProvidersAsJSONSchema() async throws {
    let key = freshKey(), seen = Seen()
    let claude = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("x")) }
    _ = try await runCloud(cloudLoop(claudeModel(claude, key: key), tools: [CloudProbe()]))
    let schema = try #require(((seen.requests[0].body["tools"] as? [[String: Any]])?.first?["input_schema"]) as? [String: Any])
    #expect(schema["type"] as? String == "object" && (schema["properties"] as? [String: Any])?["query"] != nil)
    let gkey = freshKey("AIzaTest"), gseen = Seen()
    let google = StubCloud.session(key: gkey) { request, body in gseen.add(request, body); return StubCloud.Reply(chunks: geminiText("x")) }
    _ = try await runCloud(cloudLoop(geminiModel(google, key: gkey), tools: [CloudProbe()]))
    let declaration = try #require((((gseen.requests[0].body["tools"] as? [[String: Any]])?.first?["functionDeclarations"]) as? [[String: Any]])?.first)
    #expect((declaration["parametersJsonSchema"] as? [String: Any])?["type"] as? String == "object")
}

private func cacheMarks(_ body: [String: Any]) -> Int {
    let blocks = (body["tools"] as? [[String: Any]] ?? []) + (body["system"] as? [[String: Any]] ?? []) + (body["messages"] as? [[String: Any]] ?? []).flatMap { $0["content"] as? [[String: Any]] ?? [] }
    return blocks.filter { $0["cache_control"] != nil }.count
}

@Test(arguments: [CacheTTL.hour, .fiveMinutes]) func claudeRequestsMarkTheToolsTheSystemPromptAndTheEndOfTheConversationForCaching(ttl: CacheTTL) async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_1", name: "probe", json: [#"{"query":"alpha"}"#])) : StubCloud.Reply(chunks: claudeText("Found alpha."))
    }
    let instructions = Transcript.Entry.instructions(.init(segments: [.text(.init(content: "You are Rick."))], toolDefinitions: []))
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key, ttl: ttl), tools: [CloudProbe()]), history: [instructions])
    let hour = ["type": "ephemeral", "ttl": "1h"], standard = ["type": "ephemeral"], prefix = ttl == .hour ? hour : standard
    for request in seen.requests {
        let body = request.body
        #expect((body["tools"] as? [[String: Any]])?.last?["cache_control"] as? [String: String] == prefix, "Tools are kept for an hour only when asked, else the cheaper 5 minutes")
        let system = try #require(body["system"] as? [[String: Any]])
        #expect(system.last?["text"] as? String == "You are Rick." && system.last?["cache_control"] as? [String: String] == prefix)
        let last = try #require((body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        #expect(last.last?["cache_control"] as? [String: String] == standard, "The moving end of the conversation keeps the cheaper 5 minutes")
        #expect(last.dropLast().allSatisfy { $0["cache_control"] == nil })
    }
    #expect(cacheMarks(seen.requests[0].body) == 3, "Tools, system and the one message")
    #expect(cacheMarks(seen.requests[1].body) == 4, "Tools, system and the last two messages: the API's four")
    let messages = try #require(seen.requests[1].body["messages"] as? [[String: Any]])
    let second = try #require(messages.last?["content"] as? [[String: Any]])
    #expect(second.last?["type"] as? String == "tool_result", "The breakpoint moves to the newest block each round")
    let before = try #require(messages[messages.count - 2]["content"] as? [[String: Any]])
    #expect(before.last?["type"] as? String == "tool_use" && before.last?["cache_control"] as? [String: String] == standard, "The rolling breakpoint sits on the last block before the final message")
    #expect(before.dropLast().allSatisfy { $0["cache_control"] == nil })
}

@Test func aLongToolTranscriptStillCarriesExactlyFourBreakpoints() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count < 5 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_\(seen.count)", name: "probe", json: [#"{"query":"alpha"}"#])) : StubCloud.Reply(chunks: claudeText("Found alpha."))
    }
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key, ttl: .hour), tools: [CloudProbe()]))
    #expect(seen.count == 5 && seen.requests.dropFirst().allSatisfy { cacheMarks($0.body) == 4 })
}

@Test func aOneShotRequestCarriesNoCacheBreakpoint() async throws {
    let body = try await firstBody(claudeText("x"), tools: []) { session, key in claudeModel(session, key: key, ttl: .hour) }
    #expect(cacheMarks(body) == 0)
    let withTools = try await firstBody(claudeText("x")) { session, key in claudeModel(session, key: key, ttl: .hour) }
    #expect(cacheMarks(withTools) == 3, "Tools make a follow-up round likely")
}

@Test func miniMaxKeepsTheDefaultCacheLifetimeBecauseItDocumentsNoTTL() async throws {
    let body = try await firstBody(claudeText("x")) { session, key in AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: "MiniMax-M3", baseURL: URL(string: "https://api.minimax.io/anthropic")!, dialect: .minimax, ttl: .hour) }
    #expect((body["tools"] as? [[String: Any]])?.last?["cache_control"] as? [String: String] == ["type": "ephemeral"])
    #expect(cacheMarks(body) == 3)
}

@Test func cacheCreationTokensCountTowardTheInputTotal() async throws {
    let key = freshKey()
    let session = StubCloud.session(key: key) { _, _ in
        StubCloud.Reply(chunks: sse([["type": "message_start", "message": ["usage": ["input_tokens": 10, "cache_read_input_tokens": 100, "cache_creation_input_tokens": 40]]],
                                     ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                                     ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "hi"]],
                                     ["type": "content_block_stop", "index": 0],
                                     ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 1]],
                                     ["type": "message_stop"]]))
    }
    let reply = try await LanguageModelSession(model: claudeModel(session, key: key)).respond(to: "hi")
    #expect(reply.usage.input.totalTokenCount == 150 && reply.usage.input.cachedTokenCount == 100)
}

@Test func theCloudEstimateCountsAToolsDescriptionAndName() {
    struct Wordy: Tool {
        let name = "wordy"
        let description = String(repeating: "word ", count: 700)
        func call(arguments: CloudQuery) async throws -> String { "" }
    }
    #expect(Wire.estimate([], [Wordy()]) >= 1_000)
    #expect(Wire.estimate([], [Wordy(), Wordy()]) > Wire.estimate([], [Wordy()]))
}

// MARK: Real failures reach the loop's recovery

/// `times` is how many requests fail before one succeeds. The transport sends once, so every retry is the loop's, with its backoff.
private func claudeFailing(_ first: StubCloud.Reply, times: Int = 1, then: [String] = claudeText("Recovered."), pauses: CloudPauses, context: ContextCompactor? = nil, history: [Transcript.Entry] = [], seen: Seen = Seen()) async throws -> TurnLoop.Outcome {
    let key = freshKey()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return seen.count <= times ? first : StubCloud.Reply(chunks: then) }
    return try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [CloudProbe()], pauses: pauses, context: context), history: history)
}

@Test func aRateLimitWaitsForTheProvidersRetryAfterThenSucceeds() async throws {
    let pauses = CloudPauses()
    _ = try await claudeFailing(claudeError(429, "rate_limit_error", "slow down", headers: ["retry-after": "30"]), pauses: pauses)
    #expect(isJittered(pauses.delays, from: [.seconds(30)]))
}

@Test func anOverloadedProviderIsRetriedWithBackoff() async throws {
    let pauses = CloudPauses()
    _ = try await claudeFailing(claudeError(529, "overloaded_error", "Overloaded"), times: 2, pauses: pauses)
    #expect(isJittered(pauses.delays, from: [.seconds(1), .seconds(2)]))
}

@Test func aFailureBeforeTheFirstByteIsRetriedOnceByTheLoopAndNeverByTheTransportToo() async throws {
    let replies: [(String, StubCloud.Reply, Int)] = [
        ("5xx", claudeError(503, "api_error", "down"), 1),
        ("overloaded", claudeError(529, "overloaded_error", "Overloaded"), 1),
        ("rate limit", claudeError(429, "rate_limit_error", "slow down", headers: ["retry-after": "0"]), 1),
        ("drop", StubCloud.Reply(failure: .networkConnectionLost), 1),
        ("tls", StubCloud.Reply(failure: .secureConnectionFailed), 1),
        ("error event first", StubCloud.Reply(chunks: sse([["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]]])), 1),
    ]
    for (name, reply, _) in replies {
        let pauses = CloudPauses(), seen = Seen()
        let outcome = try await claudeFailing(reply, pauses: pauses, seen: seen)
        #expect(seen.count == 2 && pauses.delays.count == 1 && !outcome.added.isEmpty, "\(name)")
    }
}

@Test func theSameRetryServesEveryWireFormat() async throws {
    let key = freshKey(), seen = Seen()
    let chat = StubCloud.session(key: key) { request, body in seen.add(request, body); return seen.count == 1 ? StubCloud.Reply(status: 502, chunks: ["bad gateway"]) : StubCloud.Reply(chunks: openAIText("ok")) }
    _ = try await runCloud(cloudLoop(openAIModel(chat, key: key), tools: [], pauses: CloudPauses()))
    #expect(seen.count == 2)
    let gKey = freshKey("AIzaTest"), gSeen = Seen()
    let google = StubCloud.session(key: gKey) { request, body in gSeen.add(request, body); return gSeen.count == 1 ? StubCloud.Reply(failure: .cannotConnectToHost) : StubCloud.Reply(chunks: geminiText("ok")) }
    _ = try await runCloud(cloudLoop(geminiModel(google, key: gKey), tools: [], pauses: CloudPauses()))
    #expect(gSeen.count == 2)
}

@Test func aFailureRetryingCannotFixOrALongRetryAfterIsLeftToTheTurn() async throws {
    var seen = Seen(), pauses = CloudPauses()
    _ = try await claudeFailing(claudeError(429, "rate_limit_error", "slow", headers: ["retry-after": "30"]), pauses: pauses, seen: seen)
    #expect(seen.count == 2 && isJittered(pauses.delays, from: [.seconds(30)]), "the transport did not wait 30 seconds itself")
    seen = Seen(); pauses = CloudPauses()
    await #expect(throws: (any Error).self) { _ = try await claudeFailing(StubCloud.Reply(failure: .notConnectedToInternet), pauses: pauses, seen: seen) }
    #expect(seen.count == 1 && pauses.delays.isEmpty, "offline fails at once and is never retried")
    seen = Seen(); pauses = CloudPauses()
    _ = try? await claudeFailing(claudeError(400, "invalid_request_error", "bad parameter"), pauses: pauses, seen: seen)
    #expect(seen.count == 1)
}

@Test func aSilentRequestIsCutOffAtTheFirstLineTimeoutAndSentOnceMoreButALaterGapIsNot() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return seen.count == 1 ? StubCloud.Reply(hang: true) : StubCloud.Reply(chunks: claudeText("Back.")) }
    let quick = AnthropicModel(transport: CloudTransport(session: session, firstLineTimeout: .milliseconds(150)) { key }, modelID: "claude-sonnet-5-5")
    let pauses = CloudPauses(), emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(quick, tools: [], pauses: pauses, emitted))
    #expect(seen.count == 2 && pauses.delays.count == 1 && emitted.texts.last == "Back.")

    let slowKey = freshKey(), slowSeen = Seen()
    let pings = Array(repeating: ": " + String(repeating: "p", count: 3_000) + "\nevent: ping\ndata: {\"type\": \"ping\"}\n\n", count: 8) + claudeText("Worth the wait.")
    let slow = StubCloud.session(key: slowKey) { request, body in slowSeen.add(request, body); return StubCloud.Reply(chunks: pings, gap: .milliseconds(150)) }
    let model = AnthropicModel(transport: CloudTransport(session: slow, firstLineTimeout: .milliseconds(1_000)) { slowKey }, modelID: "claude-sonnet-5-5")
    let later = CloudEmitted()
    _ = try await runCloud(cloudLoop(model, tools: [], later))
    #expect(slowSeen.count == 1 && later.texts.last == "Worth the wait.", "the limit ends with the first line")
}

@Test func anOverloadErrorInsideAnOpenStreamIsRetriedToo() async throws {
    let pauses = CloudPauses()
    let midStream = claudeText("par")[..<3] + sse([["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]]])
    let outcome = try await claudeFailing(StubCloud.Reply(chunks: Array(midStream)), pauses: pauses)
    #expect(isJittered(pauses.delays, from: [.seconds(1)]) && !outcome.added.isEmpty)
}

@Test func aDataLineThatIsNotJSONFailsTheStreamInsteadOfVanishing() async {
    let key = freshKey(), pauses = CloudPauses()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: ["data: <html>gateway error</html>\n\n"] + claudeText("Hi.")) }
    let model = AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: "claude-sonnet-5-5")
    do { _ = try await runCloud(cloudLoop(model, tools: [], pauses: pauses)); Issue.record("expected a throw") }
    catch let failure as HTTPFailure { #expect(failure.status == 502 && failure.message.contains("gateway error") && failure.message.contains("1 unreadable data line")) }
    catch { Issue.record("wrong error \(error)") }
}

@Test func commentsEventNamesAndBlankDataLinesAreNotLostData() async throws {
    let key = freshKey()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: [": keep-alive\n\n", "event: ping\ndata:\n\n", "id: 7\n\n"] + claudeText("Fine.")) }
    let model = AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: "claude-sonnet-5-5")
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(model, tools: [], emitted))
    #expect(emitted.texts.last == "Fine.")
}

@Test func aRejectedKeyStopsAtOnceWithTheAuthClassAndNoRetry() async {
    let pauses = CloudPauses(), seen = Seen()
    do { _ = try await claudeFailing(claudeError(401, "authentication_error", "invalid x-api-key"), pauses: pauses, seen: seen); Issue.record("expected a throw") }
    catch let failure as HTTPFailure { #expect(failure.status == 401 && ErrorClassifier.classify(failure) == .auth) }
    catch { Issue.record("wrong error \(error)") }
    #expect(pauses.delays.isEmpty && seen.count == 1)
}

@Test func aNetworkDropIsRetriedWithBackoffAndAnOfflineMacIsNot() async throws {
    for code in [URLError.Code.networkConnectionLost, .timedOut] {
        let pauses = CloudPauses()
        _ = try await claudeFailing(StubCloud.Reply(failure: code), times: 2, pauses: pauses)
        #expect(isJittered(pauses.delays, from: [.seconds(1), .seconds(2)]))
    }
}

@Test func aPromptTooLongAnswerShrinksTheTranscriptAndRetriesTheSameRound() async throws {
    let pauses = CloudPauses(), seen = Seen()
    let history = (0..<20).flatMap { [Transcript.Entry.prompt(.init(segments: [.text(.init(content: "q\($0) " + String(repeating: "w", count: 400)))])), .response(.init(segments: [.text(.init(content: "a"))]))] }
    let context = ContextCompactor(limit: 1_000_000, count: { $0.reduce(0) { total, entry in total + "\(entry)".count / 4 } })
    _ = try await claudeFailing(claudeError(400, "invalid_request_error", "prompt is too long: 210000 tokens > 200000 maximum"), pauses: pauses, context: context, history: history, seen: seen)
    #expect(seen.count == 2 && pauses.delays.isEmpty)
    let sizes = seen.requests.map { ($0.body["messages"] as? [Any])?.count ?? 0 }
    #expect(sizes[1] < sizes[0])
}

@Test func aStreamThatGoesSilentHitsTheModelStallBudgetAndIsRetried() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(hang: true) : StubCloud.Reply(chunks: claudeText("Back."))
    }
    var budget = TurnBudget(); budget.modelStall = .seconds(2)
    let pauses = CloudPauses()
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [], pauses: pauses, budget: budget))
    #expect(seen.count == 2 && isJittered(pauses.delays, from: [.seconds(1)]))
}

@Test func keepAlivePingsKeepASlowStreamFromCountingAsAStall() async throws {
    let key = freshKey(), seen = Seen()
    // The padding comment makes URLSession hand each chunk over at once, as a real connection does; tiny chunks to a stub are batched.
    let pings = Array(repeating: ": " + String(repeating: "p", count: 3_000) + "\nevent: ping\ndata: {\"type\": \"ping\"}\n\n", count: 50) + claudeText("Worth the wait.")
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: pings, gap: .milliseconds(50)) }
    // The stream outlasts the stall limit, so only the pings keep it alive. The limit is 40 times the gap so a starved test machine cannot trip it.
    var budget = TurnBudget(); budget.modelStall = .seconds(2)
    let pauses = CloudPauses(), emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [], pauses: pauses, budget: budget, emitted))
    #expect(seen.count == 1 && pauses.delays.isEmpty && emitted.texts.last == "Worth the wait.")
}

@Test func geminiRateLimitsAndMalformedCallsAreClassified() async throws {
    let key = freshKey("AIzaTest"), pauses = CloudPauses(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        switch seen.count {
        case 1: return StubCloud.Reply(status: 429, headers: ["retry-after": "7"], chunks: [#"{"error":{"code":429,"message":"quota","status":"RESOURCE_EXHAUSTED"}}"#])
        case 2: return StubCloud.Reply(chunks: sse([["candidates": [["content": ["parts": []], "finishReason": "MALFORMED_FUNCTION_CALL"]]]]))
        default: return StubCloud.Reply(chunks: geminiText("Fine."))
        }
    }
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(geminiModel(session, key: key), tools: [], pauses: pauses, emitted))
    #expect(isJittered(pauses.delays, from: [.seconds(7), .seconds(1)]) && emitted.texts.last == "Fine.")
}

@Test func aRefusalIsAGuardrailNotARetry() async {
    let key = freshKey(), pauses = CloudPauses()
    let refusal = sse([["type": "message_start", "message": ["usage": ["input_tokens": 1]]], ["type": "message_delta", "delta": ["stop_reason": "refusal"], "usage": ["output_tokens": 0]]])
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: refusal) }
    do { _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [], pauses: pauses)); Issue.record("expected a throw") }
    catch { #expect(ErrorClassifier.classify(error) == .guardrail && pauses.delays.isEmpty) }
}

@Test func enormousRepliesStreamWithoutBufferingAndArriveWhole() async throws {
    let key = freshKey()
    let pieces = (0..<400).map { chunk in "chunk\(chunk) " + (0..<250).map { "\(chunk)-\($0)" }.joined(separator: " ") }
    let events = sse([["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]]) + pieces.flatMap { sse([["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": $0]]]) } + sse([["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 9]]])
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: events) }
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [], emitted))
    #expect(emitted.texts.last == pieces.joined())
}

// MARK: Keys never leak

@Test func noProviderErrorCanCarryTheKeyInItsMessage() async {
    let key = freshKey()
    let echoes: [(String, StubCloud.Reply)] = [
        ("json", claudeError(401, "authentication_error", "invalid x-api-key \(key) and sk-ant-api03-OTHERSECRETVALUE9999")),
        ("plain", StubCloud.Reply(status: 502, chunks: ["upstream said: key=\(key)"])),
        ("google", StubCloud.Reply(status: 400, chunks: [#"{"error":{"code":400,"message":"API key not valid: AIzaSyEXAMPLEEXAMPLEEXAMPLE123 \#(key)"}}"#])),
        ("stream", StubCloud.Reply(chunks: sse([["type": "error", "error": ["type": "api_error", "message": "boom \(key)"]]]))),
    ]
    for (label, reply) in echoes {
        let session = StubCloud.session(key: key) { _, _ in reply }
        let model: any LanguageModel = label == "google" ? geminiModel(session, key: key) : claudeModel(session, key: key)
        var budget = TurnBudget(); budget.rounds = 1
        do {
            _ = try await runCloud(TurnLoop(model: model, tools: [], options: GenerationOptions(), reasons: false, budget: budget, pause: { _ in }) { _ in })
            Issue.record("\(label): expected a throw")
        } catch {
            let shown = [error.localizedDescription, "\(error)", String(reflecting: error), ChatError.explaining(error, stage: "test").localizedDescription, (error as? HTTPFailure)?.message ?? ""]
            for text in shown {
                #expect(!text.contains(key), "\(label) leaked the key: \(text)")
                #expect(!text.contains("OTHERSECRETVALUE") && !text.contains("AIzaSyEXAMPLE"), "\(label) leaked a key-shaped value: \(text)")
            }
        }
    }
}

@Test func theKeyTravelsOnlyInAHeaderNeverTheURLOrTheBody() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("ok")) }
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: []))
    let request = try #require(seen.requests.first)
    #expect(request.request.url?.absoluteString.contains(key) == false)
    #expect(!String(decoding: try JSONSerialization.data(withJSONObject: request.body), as: UTF8.self).contains(key))
}

@Test func scrubRemovesTheKeyAndKeyShapedText() {
    let cleaned = CloudTransport.scrub("a SECRET-KEY b sk-ant-api03-abcdefghijk c AIzaSyAbcdefghijklmnopqrstu", key: "SECRET-KEY")
    #expect(cleaned == "a [key] b [key] c [key]")
    #expect(CloudTransport.scrub(String(repeating: "z", count: 5_000), key: "").count == 400)
    #expect(CloudTransport.scrub("a key is a thing", key: "key") == "a key is a thing" && CloudTransport.scrub("use KEY12345 now", key: "KEY12345") == "use [key] now")
}

/// The real login Keychain, off by default so a test run never touches it. Run with RICK_REAL_KEYCHAIN_TESTS=1.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_REAL_KEYCHAIN_TESTS"] == "1")) func keysAreStoredInTheRealKeychainAndRemovedWhenDeleted() throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)", inMemory: false)
    defer { try? keychain.delete("anthropic") }
    #expect(try keychain.read("anthropic") == nil)
    try keychain.save("first", for: "anthropic")
    try keychain.save("second", for: "anthropic")
    #expect(try keychain.read("anthropic") == "second")
    try keychain.delete("anthropic")
    #expect(try keychain.read("anthropic") == nil)
}

@Test func underTestsKeysStayInMemoryAndNeverReachTheRealKeychain() throws {
    let service = "com.katipally.rick.tests.\(UUID().uuidString)"
    let keychain = Keychain(service: service)
    #expect(TestRun.isActive)
    #expect(try keychain.read("anthropic") == nil)
    try keychain.save("first", for: "anthropic")
    try keychain.save("second", for: "anthropic")
    #expect(try keychain.read("anthropic") == "second")
    #expect(try Keychain(service: service).read("anthropic") == nil, "each one is its own store")
    try keychain.delete("anthropic")
    #expect(try keychain.read("anthropic") == nil)
}

// MARK: Consent and the selected model

private func router(_ selection: SelectedModel?, keys: Set<CloudProvider> = [], consent: Set<CloudProvider> = [], online: Bool = true, pcc: Bool = true) -> ModelRouter {
    var router = ModelRouter(selection: selection, consent: ConsentLedger(consent), hasKey: { keys.contains($0) })
    router.online = { online }; router.pccReady = { pcc }
    return router
}
private let claude = SelectedModel.cloud(.anthropic, id: "claude-sonnet-5-5")

@Test func withoutConsentNothingIsSentAndTheBlockIsSaidPlainly() async throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)"), key = freshKey(), seen = Seen()
    try keychain.save(key, for: "anthropic")
    defer { try? keychain.delete("anthropic") }
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("leaked")) }
    let consent = ConsentLedger()
    let backend = try await ModelRouter(selection: claude, consent: consent, keychain: keychain, session: session).backend(local: DeferredBackend(localBackend()), box: FailureBox())
    var budget = TurnBudget(); budget.rounds = 1
    let loop = TurnLoop(model: backend.model, tools: [], options: GenerationOptions(), reasons: false, budget: budget, pause: { _ in }) { _ in }
    await #expect(throws: ChatError.self) { try await runCloud(loop) }
    #expect(seen.count == 0)
    consent.replace(with: ["anthropic"])
    let outcome = try await runCloud(loop)
    #expect(seen.count == 1 && !outcome.added.isEmpty)
    consent.replace(with: [])
    await #expect(throws: ChatError.self) { try await runCloud(loop) }
    #expect(seen.count == 1)
}

@Test func withoutAKeyTheRequestIsNeverBuilt() async throws {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)"), seen = Seen()
    let session = StubCloud.session(key: freshKey()) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("x")) }
    let backend = try await ModelRouter(selection: .cloud(.google, id: "gemini-3.8-flash"), consent: ConsentLedger([.google]), keychain: keychain, session: session).backend(local: DeferredBackend(localBackend()), box: FailureBox())
    let loop = TurnLoop(model: backend.model, tools: [], options: GenerationOptions(), reasons: false, pause: { _ in }) { _ in }
    do { _ = try await runCloud(loop); Issue.record("expected a throw") }
    catch let error as ChatError { #expect(error.localizedDescription.contains("API key")) }
    #expect(seen.count == 0)
}

@Test func theBlockerReadsTheSelectedModelAndNothingElse() {
    #expect(router(nil, keys: [.anthropic], consent: [.anthropic]).blocker() == .noModelSelected)
    #expect(router(claude, keys: [.anthropic], consent: [.anthropic]).blocker() == nil)
    #expect(router(claude, keys: [], consent: [.anthropic]).blocker()?.message.contains("API key") == true)
    #expect(router(claude, keys: [.anthropic], consent: []).blocker()?.kind == .notReady)
    #expect(router(.pcc, pcc: false).blocker()?.kind == .notReady && router(.pcc, pcc: true).blocker() == nil)
    #expect(router(claude, keys: [.anthropic], consent: [.anthropic], online: false).blocker()?.message.contains("won’t switch models") == true)
    #expect(router(.cloud(.google, id: "gemini-3.8-flash"), keys: [.anthropic], consent: [.anthropic, .google]).blocker()?.kind == .notReady, "another provider's key never stands in")
}

@Test func aSelectionKeepsItsOwnModelAndNoOtherProviderOwnsOne() {
    let r = router(.cloud(.anthropic, id: "claude-haiku-5-5"))
    #expect(r.modelID(.anthropic) == "claude-haiku-5-5" && r.modelID(.google).isEmpty)
    #expect(router(.pcc).modelID(.anthropic).isEmpty && router(nil).modelID(.anthropic).isEmpty)
}

@Test func consentAndTheSelectedModelSurviveTheSettingsFile() throws {
    var settings = RickSettings()
    #expect(settings.model == nil && settings.cloudConsent.isEmpty)
    settings.model = "google:gemini-3.8-flash"; settings.cloudConsent = ["anthropic"]
    let back = try RickSettings.decode(settings.encoded())
    #expect(back.model == "google:gemini-3.8-flash" && back.cloudConsent == ["anthropic"])
    #expect(try RickSettings.decode(Data("{}".utf8)).model == nil)
}

@Test func aFailureIsTypedByWhatWentWrongAndNamesTheModelItWontSwitchFrom() {
    let name = claude.name
    func kind(_ error: Error) -> FailureKind { ErrorClassifier.failure(for: error, model: name).kind }
    #expect(kind(HTTPFailure(status: 401)) == .auth && kind(HTTPFailure(status: 402)) == .billing && kind(HTTPFailure(status: 429)) == .rateLimited)
    #expect(kind(HTTPFailure(status: 503)) == .overloaded && kind(HTTPFailure(status: 404)) == .modelNotFound && kind(HTTPFailure(status: 413)) == .contextOverflow)
    #expect(kind(URLError(.notConnectedToInternet)) == .offline && kind(URLError(.timedOut)) == .stalled && kind(ModelStall(limit: .seconds(90))) == .stalled)
    #expect(kind(HTTPFailure(status: 400, message: "tools are not supported")) == .capabilityMissing && kind(HTTPFailure(status: 400, message: "bad field")) == .badRequest)
    let offline = ErrorClassifier.failure(for: URLError(.notConnectedToInternet), model: name)
    #expect(offline.message.contains(name) && offline.message.contains("won’t switch models") && offline.actions == [.retry])
    #expect(ErrorClassifier.failure(for: HTTPFailure(status: 401), model: name).actions == [.openSettings])
    #expect(ErrorClassifier.failure(for: HTTPFailure(status: 413), model: name).actions == [.retry])
    #expect(ModelFailure.noModelSelected.actions == [.openSettings] && ModelFailure.emptyReply(model: name).actions == [.retry])
}

// MARK: A failure ends the turn

private func routed(key: String, session: URLSession, tools: [any Tool] = [], trace: ToolTrace = ToolTrace(), local: EchoModel = EchoModel()) async throws -> (RoutedChatModel, Keychain) {
    let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
    try keychain.save(key, for: "anthropic")
    var r = ModelRouter(selection: claude, consent: ConsentLedger([.anthropic]), keychain: keychain, session: session)
    r.online = { true }; r.pccReady = { false }
    let made = await RoutedChatModel.make(router: r, local: DeferredBackend(localBackend(local))) { FoundationChatModel(backend: $0, tools: tools, trace: trace) }
    return (made, keychain)
}

private func drain(_ model: some ChatModel) async -> (events: [ModelStreamEvent], error: Error?) {
    var events: [ModelStreamEvent] = []
    do { for try await event in model.stream(ModelRequest(messages: [.user("hi")])) { events.append(event) } }
    catch { return (events, error) }
    return (events, nil)
}

@Test func aRejectedKeyEndsTheTurnWithThatModelsErrorAndTheLocalModelIsNeverAsked() async throws {
    let key = freshKey(), local = EchoModel()
    let session = StubCloud.session(key: key) { _, _ in claudeError(401, "authentication_error", "invalid x-api-key") }
    let (model, keychain) = try await routed(key: key, session: session, local: local)
    defer { try? keychain.delete("anthropic") }
    let result = await drain(model)
    #expect(result.error != nil && local.log.count == 0)
    #expect(!result.events.contains { $0 == .textSnapshot("Local says hi.") })
    #expect(!result.events.contains { if case .notice(let text) = $0 { text.contains("fallback") } else { false } })
    await model.finished()
}

@Test func aTurnThatAlreadyRanAToolIsNeverReplayed() async throws {
    let key = freshKey(), seen = Seen(), trace = ToolTrace(), tool = CloudProbe(trace: trace), local = EchoModel()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: claudeToolUse(id: "toolu_1", name: "probe", json: [#"{"query":"alpha"}"#])) : claudeError(401, "authentication_error", "invalid x-api-key")
    }
    let (model, keychain) = try await routed(key: key, session: session, tools: [tool], trace: trace, local: local)
    defer { try? keychain.delete("anthropic") }
    let result = await drain(model)
    #expect(tool.ran == ["alpha"] && local.log.count == 0 && result.error != nil)
}

@Test func offlineWithNoKeyTheTurnFailsInsteadOfAnsweringOnThisMac() async throws {
    let local = EchoModel()
    var r = ModelRouter(selection: claude, consent: ConsentLedger(), keychain: Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)"))
    r.online = { false }; r.pccReady = { false }
    let made = await RoutedChatModel.make(router: r, local: DeferredBackend(localBackend(local))) { FoundationChatModel(backend: $0) }
    let result = await drain(made)
    #expect(result.error != nil && local.log.count == 0)
}

// MARK: Not run by default

@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LIVE_PCC_TESTS"] == "1"))
func realPrivateCloudComputeAnswersOrFailsHonestly() async throws {
    let model = PrivateCloudComputeLanguageModel()
    print("PCC availability:", model.availability, "isAvailable:", model.isAvailable)
    do { print("PCC reply:", try await LanguageModelSession(model: model).respond(to: "Reply with the single word ok.").content) }
    catch { print("PCC error:", String(reflecting: error), "class:", ErrorClassifier.classify(error)) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_LIVE_ANTHROPIC_KEY"] != nil))
func realClaudeAnswers() async throws {
    let key = ProcessInfo.processInfo.environment["RICK_LIVE_ANTHROPIC_KEY"]!
    let model = AnthropicModel(transport: CloudTransport { key }, modelID: CloudProvider.anthropic.models.last!)
    print("CLAUDE reply:", try await LanguageModelSession(model: model).respond(to: "Reply with the single word ok.").content)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_LIVE_GOOGLE_KEY"] != nil))
func realGeminiAnswers() async throws {
    let key = ProcessInfo.processInfo.environment["RICK_LIVE_GOOGLE_KEY"]!
    let model = GoogleModel(transport: CloudTransport { key }, modelID: CloudProvider.google.models.last!)
    print("GEMINI reply:", try await LanguageModelSession(model: model).respond(to: "Reply with the single word ok.").content)
}

@Test func providerFailuresMapToTheSpecsClasses() {
    #expect(ErrorClassifier.classify(HTTPFailure(status: 400, message: "prompt is too long: 9 > 8")) == .contextOverflow)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 400, message: "The input token count exceeds the maximum number of tokens allowed")) == .contextOverflow)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 400, message: "bad field")) == .fatal)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 402)) == .billing)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 504)) == .retryable)
    #expect(ErrorClassifier.classify(PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "x"))) == .retryable)
    #expect(ErrorClassifier.classify(PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(debugDescription: "x"))) == .fatal)
    #expect(HTTPFailure(status: 402, message: "Your credit balance is too low").localizedDescription.contains("credit balance"))
}

@Test func aWireThatPingsGetsNinetySecondsOfSilenceOneThatDoesNotGetFiveMinutesAndALocalOneNinety() async throws {
    func stall(_ selection: SelectedModel) async throws -> Duration {
        let router = ModelRouter(selection: selection, consent: ConsentLedger([.anthropic, .openrouter, .openai]), keychain: Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)"))
        return try await router.backend(local: DeferredBackend(localBackend()), box: FailureBox()).modelStall
    }
    #expect(try await stall(.cloud(.anthropic, id: "claude-sonnet-5-5")) == ModelRouter.cloudKeepAliveStall)
    #expect(try await stall(.cloud(.openrouter, id: "anthropic/claude-sonnet-5.5")) == ModelRouter.cloudKeepAliveStall)
    #expect(try await stall(.cloud(.openai, id: "gpt-5.6-terra")) == ModelRouter.cloudModelStall, "Chat Completions says nothing while a model reasons")
    #expect(ModelRouter.cloudKeepAliveStall == .seconds(90) && ModelRouter.cloudModelStall == .seconds(300))
    #expect(try await stall(.apple) == .seconds(90))
}

@Test func theModelArgumentNamesExactlyTheRoutesSettingsKnows() {
    #expect(Set(ModelArgument.providers) == Set(CloudProvider.allCases.map(\.rawValue)))
    for text in ["apple", "pcc"] + CloudProvider.allCases.map(\.rawValue) { #expect(ModelArgument(text)?.route == text) }
    for text in ["auto", "local", "mistral", "anthropic:"] { #expect(ModelArgument(text) == nil) }
}

@Test func aGeminiRoundThatMayNotCallToolsSetsFunctionCallingToNoneBesideTheTools() async throws {
    let make = { (session: URLSession, key: String) in geminiModel(session, key: key) }
    let off = try await firstBody(geminiText("ok"), allowsTools: false, make)
    let mode = ((off["toolConfig"] as? [String: Any])?["functionCallingConfig"] as? [String: String])?["mode"]
    #expect(mode == "NONE" && off["tools"] != nil)
    #expect(try await firstBody(geminiText("ok"), make)["toolConfig"] == nil)
}

@Test func anEarlierTurnsToolUseReachesClaudeAsPairedToolUseAndToolResultBlocks() async throws {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("ok")) }
    let stored = NeutralMessage(role: .assistant, content: [
        .text("Looking."),
        .tool(ToolStep(id: "step-1", name: "probe", argument: "query alpha", status: .done, result: "x", call: .init(name: "probe", arguments: #"{"query":"alpha"}"#, result: "RESULT:alpha"))),
        .text("Found it.")])
    let prepared = try LocalTranscript.prepare(ModelRequest(messages: [.user("first"), stored, .user("second")]), replaying: ["probe"])
    _ = try await runCloud(cloudLoop(claudeModel(session, key: key), tools: [CloudProbe()]), history: prepared.history)
    let messages = try #require(seen.requests.first?.body["messages"] as? [[String: Any]])
    #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user", "assistant", "user"])
    let assistant = try #require(messages[1]["content"] as? [[String: Any]])
    #expect(assistant.map { $0["type"] as? String } == ["text", "tool_use"])
    #expect(assistant[1]["id"] as? String == "step-1" && assistant[1]["name"] as? String == "probe" && (assistant[1]["input"] as? [String: String]) == ["query": "alpha"])
    let result = try #require((messages[2]["content"] as? [[String: Any]])?.first)
    #expect(result["type"] as? String == "tool_result" && result["tool_use_id"] as? String == "step-1" && result["content"] as? String == "RESULT:alpha")
    #expect((messages[3]["content"] as? [[String: Any]])?.first?["text"] as? String == "Found it.")
}

// MARK: Output limit

private let cutOff = "Reply cut off at the length limit."

private func claudeCut(_ blockStart: [String: Any], delta: [String: Any]) -> [String] {
    sse([["type": "message_start", "message": ["usage": ["input_tokens": 10]]],
         ["type": "content_block_start", "index": 0, "content_block": blockStart],
         ["type": "content_block_delta", "index": 0, "delta": delta],
         ["type": "message_delta", "delta": ["stop_reason": "max_tokens"], "usage": ["output_tokens": 9]]])
}

/// The notice reaches the reply, or the half call is never run and the round fails.
private func cutOffOutcome<M: LanguageModel>(_ model: (URLSession, String) -> M, chunks: [String]) async -> (texts: [String], ran: [String], error: Error?) {
    let key = freshKey(), tool = CloudProbe(), emitted = CloudEmitted()
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: chunks) }
    var budget = TurnBudget(); budget.rounds = 1
    do { _ = try await runCloud(cloudLoop(model(session, key), tools: [tool], pauses: CloudPauses(), budget: budget, emitted)) }
    catch { return (emitted.texts, tool.ran, error) }
    return (emitted.texts, tool.ran, nil)
}

@Test func aStreamThatEndsBeforeTheModelFinishedIsACutConnectionAndACompleteOneIsNot() async {
    func cut(_ result: (texts: [String], ran: [String], error: Error?)) -> Bool { (result.error as? URLError)?.code == .networkConnectionLost }
    #expect(await cut(cutOffOutcome({ claudeModel($0, key: $1) }, chunks: Array(claudeText("Hello there").dropLast(2)))), "claude truncated")
    #expect(await cut(cutOffOutcome({ openAIModel($0, key: $1) }, chunks: Array(openAIText("Hello there", done: false).prefix(2)))), "openai truncated")
    #expect(await cut(cutOffOutcome({ responsesModel($0, key: $1) }, chunks: Array(responsesText("Hello there").dropLast()))), "responses truncated")
    #expect(await cut(cutOffOutcome({ geminiModel($0, key: $1) }, chunks: sse([["candidates": [["content": ["role": "model", "parts": [["text": "Hello"]]]]]]]))), "gemini truncated")
    #expect(await cutOffOutcome({ claudeModel($0, key: $1) }, chunks: claudeText("Hello there")).error == nil, "claude complete")
    #expect(await cutOffOutcome({ openAIModel($0, key: $1) }, chunks: openAIText("Hello there")).error == nil, "openai complete")
    #expect(await cutOffOutcome({ openAIModel($0, key: $1) }, chunks: Array(openAIText("Hello there").prefix(2)) + ["data: [DONE]\n\n"]).error == nil, "openai DONE alone")
    #expect(await cutOffOutcome({ responsesModel($0, key: $1) }, chunks: responsesText("Hello there")).error == nil, "responses complete")
    #expect(await cutOffOutcome({ geminiModel($0, key: $1) }, chunks: geminiText("Hello there")).error == nil, "gemini complete")
}

@Test func aClaudeReplyCutAtMaxTokensCarriesTheNotice() async {
    let result = await cutOffOutcome({ claudeModel($0, key: $1) }, chunks: claudeCut(["type": "text", "text": ""], delta: ["type": "text_delta", "text": "Partial"]))
    #expect(result.error == nil && result.texts.last?.hasSuffix(cutOff) == true && result.texts.last?.hasPrefix("Partial") == true)
}

@Test func aClaudeToolCallCutAtMaxTokensIsNotRun() async {
    let call: [String: Any] = ["type": "tool_use", "id": "toolu_1", "name": "probe", "input": [String: String]()]
    let result = await cutOffOutcome({ claudeModel($0, key: $1) }, chunks: claudeCut(call, delta: ["type": "input_json_delta", "partial_json": #"{"query":"al"#]))
    #expect(result.ran.isEmpty && (result.error as? HTTPFailure)?.status == 502)
}

@Test func aGeminiReplyCutAtMaxTokensCarriesTheNotice() async {
    let chunks = sse([["candidates": [["content": ["role": "model", "parts": [["text": "Partial"]]], "finishReason": "MAX_TOKENS"]]]])
    let result = await cutOffOutcome({ geminiModel($0, key: $1) }, chunks: chunks)
    #expect(result.error == nil && result.texts.last?.hasSuffix(cutOff) == true)
}

@Test func aGeminiToolCallCutAtMaxTokensIsNotRun() async {
    let chunks = sse([["candidates": [["content": ["role": "model", "parts": [["functionCall": ["name": "probe", "args": ["query": "al"]]]]], "finishReason": "MAX_TOKENS"]]]])
    let result = await cutOffOutcome({ geminiModel($0, key: $1) }, chunks: chunks)
    #expect(result.ran.isEmpty && (result.error as? HTTPFailure)?.status == 502)
}

@Test func anOpenAIChatReplyCutAtLengthCarriesTheNoticeAndACutToolCallIsNotRun() async {
    let text = await cutOffOutcome({ openAIModel($0, key: $1) }, chunks: openAIText("Partial reply", finish: "length"))
    #expect(text.error == nil && text.texts.last?.hasSuffix(cutOff) == true)
    let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function", "function": ["name": "probe", "arguments": #"{"query":"al"#]]
    let cut = await cutOffOutcome({ openAIModel($0, key: $1) }, chunks: sse([openAIChunk(["tool_calls": [call]]), openAIChunk([:], finish: "length")]))
    #expect(cut.ran.isEmpty && (cut.error as? HTTPFailure)?.status == 502)
}

@Test func aResponsesReplyCutAtMaxOutputTokensCarriesTheNoticeAndACutToolCallIsNotRun() async {
    let incomplete: [String: Any] = ["type": "response.incomplete", "response": ["incomplete_details": ["reason": "max_output_tokens"], "usage": ["input_tokens": 1, "output_tokens": 1]]]
    let text = await cutOffOutcome({ responsesModel($0, key: $1) }, chunks: sse([["type": "response.output_text.delta", "item_id": "msg_1", "delta": "Partial"], incomplete]))
    #expect(text.error == nil && text.texts.last?.hasSuffix(cutOff) == true)
    let item: [String: Any] = ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "probe", "arguments": ""]
    let cut = await cutOffOutcome({ responsesModel($0, key: $1) }, chunks: sse([["type": "response.output_item.added", "item": item], ["type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": #"{"query":"al"#], incomplete]))
    #expect(cut.ran.isEmpty && (cut.error as? HTTPFailure)?.status == 502)
}

@Suite struct LineSplitterTests {
    private func lines(_ chunks: [[UInt8]], limit: Int = LineSplitter.maxLine) throws -> [String] {
        var splitter = LineSplitter(limit: limit)
        var out: [String] = []
        for byte in chunks.joined() { if let line = try splitter.push(byte) { out.append(line) } }
        if let rest = splitter.finish() { out.append(rest) }
        return out
    }

    @Test func splitsOnLineFeedAndStripsCarriageReturn() throws {
        #expect(try lines([Array("data: a\r\n\r\ndata: b\n".utf8)]) == ["data: a", "", "data: b"])
    }

    @Test func keepsUnterminatedLastLine() throws {
        #expect(try lines([Array("one\ntwo".utf8)]) == ["one", "two"])
    }

    @Test func multiByteCharacterSplitAcrossChunksSurvives() throws {
        let bytes = Array("data: caf\u{E9} \u{1F600}\n".utf8)
        #expect(try lines([Array(bytes[0..<10]), Array(bytes[10..<13]), Array(bytes[13...])]) == ["data: caf\u{E9} \u{1F600}"])
    }

    @Test func oversizedLineFails() {
        #expect(throws: HTTPFailure.self) { try lines([Array(repeating: 0x61, count: 9)], limit: 8) }
    }

    @Test func lineAtTheLimitPasses() throws {
        #expect(try lines([Array("12345678\n".utf8)], limit: 8) == ["12345678"])
    }

    @Test func dataChunksYieldLinesInOrder() throws {
        var splitter = LineSplitter()
        var out = try splitter.push(Data("a\r\nb".utf8))
        out += try splitter.push(Data("\nc".utf8))
        if let rest = splitter.finish() { out.append(rest) }
        #expect(out == ["a", "b", "c"])
    }
}

@Generable struct CloudReplyShape {
    @Guide(description: "A name", .minimumCount(2)) var tags: [String]
    @Guide(.range(1...5)) var rating: Int
    var note: String?
}

@Test func aStructuredReplyAsksForAJSONSchemaWithoutUnsupportedBounds() async throws {
    func sentBody(structured: Bool) async throws -> [String: Any] {
        let key = freshKey(), seen = Seen()
        let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: claudeText("{}")) }
        let chat = LanguageModelSession(model: claudeModel(session, key: key))
        if structured { _ = try? await chat.respond(to: "x", generating: CloudReplyShape.self) } else { _ = try await chat.respond(to: "x") }
        return try #require(seen.requests.first).body
    }
    let format = try #require(((try await sentBody(structured: true))["output_config"] as? [String: Any])?["format"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema")
    let schema = try #require(format["schema"] as? [String: Any])
    #expect(schema["additionalProperties"] as? Bool == false)
    let text = String(decoding: try JSONSerialization.data(withJSONObject: schema), as: UTF8.self)
    for keyword in ["minimum", "maximum", "minItems", "x-order"] { #expect(!text.contains("\"\(keyword)\""), "\(keyword) must not reach the API") }
    let plain = try await sentBody(structured: false)
    #expect((plain["output_config"] as? [String: Any])?["format"] == nil)
}

private func structuredBody<M: LanguageModel>(_ reply: [String], structured: Bool, _ make: (URLSession, String) -> M) async throws -> [String: Any] {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: reply) }
    let chat = LanguageModelSession(model: make(session, key))
    if structured { _ = try? await chat.respond(to: "x", generating: CloudReplyShape.self) } else { _ = try await chat.respond(to: "x") }
    return try #require(seen.requests.first).body
}

private func expectStrictClosed(_ schema: [String: Any]) {
    #expect(schema["additionalProperties"] as? Bool == false && schema["required"] as? [String] == ["note", "rating", "tags"])
    let text = String(decoding: (try? JSONSerialization.data(withJSONObject: schema)) ?? Data(), as: UTF8.self)
    for keyword in ["minimum", "maximum", "minItems", "x-order"] { #expect(!text.contains("\"\(keyword)\"")) }
    let note = (schema["properties"] as? [String: Any])?["note"] as? [String: Any]
    #expect((note?["anyOf"] as? [[String: Any]])?.last?["type"] as? String == "null")
}

@Test func aNullOptionalDecodesToNil() throws {
    let reply = try CloudReplyShape(GeneratedContent(json: #"{"tags":["a","b"],"rating":3,"note":null}"#))
    #expect(reply.note == nil && reply.rating == 3)
}

@Test func openAIChatAsksForAStrictJSONSchemaOnlyWhenOneIsGiven() async throws {
    let openAI: (URLSession, String) -> OpenAIChatModel = { openAIModel($0, key: $1, quirks: .openAI) }
    let body = try await structuredBody(openAIText("{}"), structured: true, openAI)
    let format = try #require(body["response_format"] as? [String: Any]), json = try #require(format["json_schema"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema" && json["strict"] as? Bool == true && json["name"] as? String == "reply")
    expectStrictClosed(try #require(json["schema"] as? [String: Any]))
    #expect(try await structuredBody(openAIText("hi"), structured: false, openAI)["response_format"] == nil)
}

@Test func anOpenAICompatibleServerIsNotToldItEnforcesSchemas() {
    let session = URLSession(configuration: .ephemeral)
    #expect(!openAIModel(session, key: "k").capabilities.contains(.guidedGeneration))
    #expect(openAIModel(session, key: "k", quirks: .openAI).capabilities.contains(.guidedGeneration))
}

@Test func theResponsesAPIAsksForAStrictJSONSchemaOnlyWhenOneIsGiven() async throws {
    let body = try await structuredBody(responsesText("{}"), structured: true) { responsesModel($0, key: $1) }
    let format = try #require((body["text"] as? [String: Any])?["format"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema" && format["strict"] as? Bool == true && format["name"] as? String == "reply")
    expectStrictClosed(try #require(format["schema"] as? [String: Any]))
    #expect(try await structuredBody(responsesText("hi"), structured: false) { responsesModel($0, key: $1) }["text"] == nil)
}

@Test func geminiAsksForAJSONSchemaOnlyWhenOneIsGiven() async throws {
    let body = try await structuredBody(geminiText("{}"), structured: true) { geminiModel($0, key: $1) }
    let config = try #require(body["generationConfig"] as? [String: Any])
    #expect(config["responseMimeType"] as? String == "application/json")
    let schema = try #require(config["responseJsonSchema"] as? [String: Any])
    #expect(schema["additionalProperties"] as? Bool == false && schema["required"] as? [String] == ["rating", "tags"])
    let plain = try #require(try await structuredBody(geminiText("hi"), structured: false) { geminiModel($0, key: $1) }["generationConfig"] as? [String: Any])
    #expect(plain["responseMimeType"] == nil && plain["responseJsonSchema"] == nil)
}
