import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RModels

private func failure(_ reply: StubCloud.Reply, key: String) async -> Error? {
    let session = StubCloud.session(key: key) { _, _ in reply }
    var budget = TurnBudget(); budget.rounds = 1
    do {
        _ = try await runCloud(TurnLoop(model: responsesModel(session, key: key), tools: [], options: GenerationOptions(), reasons: false, budget: budget, pause: { _ in }) { _ in })
        return nil
    } catch { return error }
}

@Test func theResponsesRequestIsStatelessAndAsksForEncryptedReasoning() async throws {
    let key = freshKey("sk-test-"), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: responsesText("Hello there")) }
    let instructions = Transcript.Entry.instructions(.init(segments: [.text(.init(content: "You are Rick."))], toolDefinitions: []))
    _ = try await runCloud(cloudLoop(responsesModel(session, key: key, id: "gpt-5.6-sol", effort: .high), tools: [CloudProbe()]), history: [instructions])
    let first = try #require(seen.requests.first)
    #expect(first.request.url?.absoluteString == "https://api.openai.com/v1/responses" && first.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
    let body = first.body
    #expect(body["stream"] as? Bool == true && body["store"] as? Bool == false && body["include"] as? [String] == ["reasoning.encrypted_content"])
    #expect(body["instructions"] as? String == "You are Rick." && body["max_output_tokens"] as? Int == ModelRouter.cloudReplyTokens)
    #expect((body["reasoning"] as? [String: String]) == ["effort": "high", "summary": "auto"])
    let message = try #require((body["input"] as? [[String: Any]])?.first)
    #expect(message["type"] as? String == "message" && message["role"] as? String == "user")
    #expect(((message["content"] as? [[String: Any]])?.first?["type"] as? String) == "input_text")
    let tool = try #require((body["tools"] as? [[String: Any]])?.first)
    #expect(tool["type"] as? String == "function" && tool["name"] as? String == "probe" && tool["strict"] as? Bool == false)
    #expect((tool["parameters"] as? [String: Any])?["type"] as? String == "object" && tool["function"] == nil)
}

@Test func theDefaultEffortSendsNoReasoningObject() async throws {
    let body = try await firstBody(responsesText("x")) { session, key in responsesModel(session, key: key) }
    #expect(body["reasoning"] == nil)
}

@Test func aFunctionCallStreamsIntoAToolRoundAndItsResultAndReasoningGoBack() async throws {
    let key = freshKey("sk-test-"), seen = Seen(), tool = CloudProbe()
    let session = StubCloud.session(key: key) { request, body in
        seen.add(request, body)
        return seen.count == 1 ? StubCloud.Reply(chunks: responsesToolCall(callID: "call_1", name: "probe", json: [#"{"que"#, #"ry":"alpha"}"#])) : StubCloud.Reply(chunks: responsesText("Found alpha."))
    }
    let emitted = CloudEmitted()
    _ = try await runCloud(cloudLoop(responsesModel(session, key: key), tools: [tool], emitted))
    #expect(tool.ran == ["alpha"] && emitted.texts.last == "Found alpha.")
    let input = try #require(seen.requests[1].body["input"] as? [[String: Any]])
    #expect(input.map { $0["type"] as? String } == ["message", "reasoning", "function_call", "function_call_output"])
    #expect(input[1]["encrypted_content"] as? String == "ENC1" && input[1]["id"] as? String == "rs_1")
    #expect(input[2]["call_id"] as? String == "call_1" && input[2]["name"] as? String == "probe" && (input[2]["arguments"] as? String)?.contains("alpha") == true)
    #expect(input[3]["call_id"] as? String == "call_1" && input[3]["output"] as? String == "RESULT:alpha")
}

@Test func aCallWhoseArgumentsOnlyArriveWithTheDoneEventStillRuns() async throws {
    let key = freshKey("sk-test-"), tool = CloudProbe()
    let session = StubCloud.session(key: key) { _, body in
        let item: [String: Any] = ["type": "function_call", "id": "fc_9", "call_id": "call_9", "name": "probe", "arguments": #"{"query":"beta"}"#]
        let first = !String(decoding: body, as: UTF8.self).contains("function_call_output")
        return StubCloud.Reply(chunks: first ? sse([["type": "response.output_item.done", "item": item], responsesCompleted()]) : responsesText("ok"))
    }
    _ = try await runCloud(cloudLoop(responsesModel(session, key: key), tools: [tool]))
    #expect(tool.ran == ["beta"])
}

@Test func responsesUsageCountsCachedAndReasoningTokens() async throws {
    let key = freshKey("sk-test-")
    let session = StubCloud.session(key: key) { _, _ in StubCloud.Reply(chunks: responsesText("Hi", reasoning: "Hmm.")) }
    let emitted = CloudEmitted()
    let outcome = try await runCloud(cloudLoop(responsesModel(session, key: key), tools: [], emitted))
    #expect(outcome.outputTokens == 7)
    let reply = try await LanguageModelSession(model: responsesModel(session, key: key)).respond(to: "hi")
    #expect(reply.usage.input.totalTokenCount == 12 && reply.usage.input.cachedTokenCount == 4 && reply.usage.output.reasoningTokenCount == 2)
}

@Test func responsesFailuresKeepTheStatusTheClassifierReads() async throws {
    let key = freshKey("sk-test-")
    func status(_ fields: [String: Any]) async -> Int? {
        let event = fields.merging(["type": "error"]) { $1 }
        return (await failure(StubCloud.Reply(chunks: sse([event])), key: key) as? HTTPFailure)?.status
    }
    #expect(await status(["code": "rate_limit_exceeded", "message": "slow down"]) == 429)
    #expect(await status(["code": "insufficient_quota", "message": "no credit"]) == 429)
    #expect(await status(["code": "invalid_api_key", "message": "bad key"]) == 401)
    #expect(await status(["code": "server_error", "message": "oops"]) == 500)
    let overflow = await failure(StubCloud.Reply(chunks: sse([["type": "response.failed", "response": ["error": ["code": "context_length_exceeded", "message": "Too many tokens"]]]])), key: key) as? HTTPFailure
    #expect(overflow?.status == 400 && overflow?.message.localizedCaseInsensitiveContains("context length") == true)
    #expect(overflow?.overflowsContext == true)
    let tooLong = await failure(StubCloud.Reply(chunks: sse([["type": "response.failed", "response": ["error": ["code": "invalid_prompt", "message": "Input exceeds the token limit"]]]])), key: key) as? HTTPFailure
    #expect(tooLong?.overflowsContext == true)
    #expect(await status(["code": "invalid_prompt", "message": "Prompt flagged"]) == 400)
}

@Test func aRefusalInTheStreamIsADeclinedReply() async throws {
    let key = freshKey("sk-test-")
    let error = await failure(StubCloud.Reply(chunks: sse([["type": "response.refusal.done", "refusal": "I can't help with that."]])), key: key)
    #expect(error != nil)
}
