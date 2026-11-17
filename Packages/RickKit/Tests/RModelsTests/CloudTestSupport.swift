import Foundation
import FoundationModels
import os
import Testing
@testable import RChat
@testable import RModels

/// Answers cloud requests from a closure, keyed by the fake API key in the request, so tests can run side by side with no network.
/// A request with no key is found by the id its session was made with.
final class StubCloud: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [String] = []
        var gap = Duration.zero
        var hang = false
        var failure: URLError.Code?
    }
    typealias Handler = @Sendable (URLRequest, Data) -> Reply
    static let handlers = OSAllocatedUnfairLock(initialState: [String: Handler]())
    private var feeding: Task<Void, Never>?

    static func session(key: String, _ handler: @escaping Handler) -> URLSession {
        handlers.withLock { $0[key] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubCloud.self]
        configuration.httpAdditionalHeaders = ["x-stub-id": key]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close()
        }
        let bearer = request.value(forHTTPHeaderField: "Authorization").flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil }
        let key = request.value(forHTTPHeaderField: "x-api-key") ?? request.value(forHTTPHeaderField: "x-goog-api-key") ?? bearer ?? request.value(forHTTPHeaderField: "x-stub-id") ?? ""
        let reply = Self.handlers.withLock { $0[key] }?(request, body) ?? Reply(status: 500)
        if let code = reply.failure { client?.urlProtocol(self, didFailWithError: URLError(code)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!, cacheStoragePolicy: .notAllowed)
        feeding = Task { [client] in
            for chunk in reply.chunks {
                if reply.gap > .zero { try? await Task.sleep(for: reply.gap) }
                if Task.isCancelled { return }
                client?.urlProtocol(self, didLoad: Data(chunk.utf8))
            }
            if reply.hang { try? await Task.sleep(for: .seconds(60)) }
            else if !Task.isCancelled { client?.urlProtocolDidFinishLoading(self) }
        }
    }
    override func stopLoading() { feeding?.cancel() }
}

/// Every request a stub saw, in order.
/// A model list is read with a GET before the first reply is sized, so only a test about listing asks to see those.
final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private let lists: Bool
    private var all: [(request: URLRequest, body: [String: Any])] = []
    init(lists: Bool = false) { self.lists = lists }
    func add(_ request: URLRequest, _ body: Data) { guard lists || request.httpMethod == "POST" else { return }; lock.withLock { all.append((request, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])) } }
    var requests: [(request: URLRequest, body: [String: Any])] { lock.withLock { all } }
    var count: Int { lock.withLock { all.count } }
}

func sse(_ events: [[String: Any]]) -> [String] {
    events.map { "data: " + String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! + "\n\n" }
}

func claudeText(_ text: String) -> [String] {
    sse([["type": "message_start", "message": ["usage": ["input_tokens": 10]]],
         ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
         ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]],
         ["type": "content_block_stop", "index": 0],
         ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 5]],
         ["type": "message_stop"]])
}

func claudeToolUse(id: String, name: String, json: [String], signature: String = "SIG1") -> [String] {
    sse([["type": "message_start", "message": ["usage": ["input_tokens": 10]]],
         ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]],
         ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Let me look."]],
         ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": signature]],
         ["type": "content_block_stop", "index": 0],
         ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: String]()]]]
        + json.map { ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": $0]] }
        + [["type": "content_block_stop", "index": 1],
           ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 20]]])
}

func claudeError(_ status: Int, _ type: String, _ message: String, headers: [String: String] = [:]) -> StubCloud.Reply {
    StubCloud.Reply(status: status, headers: headers, chunks: [String(data: try! JSONSerialization.data(withJSONObject: ["type": "error", "error": ["type": type, "message": message]]), encoding: .utf8)!])
}

func geminiText(_ text: String) -> [String] {
    sse([["candidates": [["content": ["role": "model", "parts": [["text": text]]], "finishReason": "STOP"]], "usageMetadata": ["promptTokenCount": 8, "candidatesTokenCount": 3]]])
}

func geminiCall(name: String, args: [String: Any], signature: String) -> [String] {
    sse([["candidates": [["content": ["role": "model", "parts": [["functionCall": ["name": name, "args": args], "thoughtSignature": signature]]], "finishReason": "STOP"]]]])
}

func openAIChunk(_ delta: [String: Any], finish: String? = nil) -> [String: Any] {
    ["choices": [["index": 0, "delta": delta, "finish_reason": finish.map { $0 as Any } ?? NSNull()]]]
}

/// Text in two pieces, a finish chunk, a usage chunk with no choices, and `[DONE]` unless `done` is false.
func openAIText(_ text: String, reasoning: String? = nil, finish: String = "stop", done: Bool = true) -> [String] {
    let half = text.index(text.startIndex, offsetBy: text.count / 2)
    return sse((reasoning.map { [openAIChunk(["reasoning_content": $0])] } ?? [])
        + [openAIChunk(["role": "assistant", "content": String(text[..<half])]), openAIChunk(["content": String(text[half...])]), openAIChunk([:], finish: finish),
           ["choices": [], "usage": ["prompt_tokens": 12, "completion_tokens": 7, "prompt_tokens_details": ["cached_tokens": 4]]]])
        + (done ? ["data: [DONE]\n\n"] : [])
}

/// One tool call with its arguments split into `json` pieces. `indexed` false leaves out `index`, as some servers do after the first piece.
func openAIToolCall(id: String, name: String, json: [String], reasoning: String? = nil, indexed: Bool = true, done: Bool = true) -> [String] {
    func call(_ fields: [String: Any], _ arguments: String) -> [String: Any] {
        openAIChunk(["tool_calls": [(indexed ? ["index": 0] : [:]).merging(fields) { $1 }.merging(["function": (fields["function"] as? [String: Any] ?? [:]).merging(["arguments": arguments]) { $1 }]) { $1 }]])
    }
    return sse((reasoning.map { [openAIChunk(["reasoning_content": $0])] } ?? []) + [call(["id": id, "type": "function", "function": ["name": name]], json.first ?? "")]
        + json.dropFirst().map { call(indexed ? [:] : ["id": id], $0) }
        + [openAIChunk([:], finish: "tool_calls")]) + (done ? ["data: [DONE]\n\n"] : [])
}

func responsesCompleted(_ extra: [String: Any] = [:]) -> [String: Any] {
    ["type": "response.completed", "response": ["usage": ["input_tokens": 12, "output_tokens": 7, "input_tokens_details": ["cached_tokens": 4], "output_tokens_details": ["reasoning_tokens": 2]]].merging(extra) { $1 }]
}

/// Text in two pieces, a reasoning summary first when given, and the completed event with usage.
func responsesText(_ text: String, reasoning: String? = nil) -> [String] {
    let half = text.index(text.startIndex, offsetBy: text.count / 2)
    return sse((reasoning.map { [["type": "response.reasoning_summary_text.delta", "item_id": "rs_1", "delta": $0]] } ?? [])
        + [["type": "response.output_text.delta", "item_id": "msg_1", "delta": String(text[..<half])], ["type": "response.output_text.delta", "item_id": "msg_1", "delta": String(text[half...])], responsesCompleted()])
}

/// One reasoning item with encrypted content, then a function call whose arguments arrive in `json` pieces.
func responsesToolCall(callID: String, name: String, json: [String], encrypted: String = "ENC1") -> [String] {
    let item: [String: Any] = ["type": "function_call", "id": "fc_1", "call_id": callID, "name": name, "arguments": ""]
    return sse([["type": "response.output_item.added", "item": ["type": "reasoning", "id": "rs_1"]],
                ["type": "response.reasoning_summary_text.delta", "item_id": "rs_1", "delta": "Let me look."],
                ["type": "response.output_item.done", "item": ["type": "reasoning", "id": "rs_1", "encrypted_content": encrypted]],
                ["type": "response.output_item.added", "item": item]]
        + json.map { ["type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": $0] }
        + [["type": "response.function_call_arguments.done", "item_id": "fc_1", "arguments": json.joined()],
           ["type": "response.output_item.done", "item": item.merging(["arguments": json.joined()]) { $1 }],
           responsesCompleted()])
}

@Generable struct CloudQuery { var query: String }

final class CloudProbe: Tool, @unchecked Sendable {
    typealias Arguments = CloudQuery
    let name = "probe"
    let description = "Looks something up."
    private let lock = NSLock()
    private var queries: [String] = []
    let trace: ToolTrace
    init(trace: ToolTrace = ToolTrace()) { self.trace = trace }
    var ran: [String] { lock.withLock { queries } }
    func call(arguments: CloudQuery) async throws -> String {
        try await trace.run("probe") { lock.withLock { queries.append(arguments.query) }; return "RESULT:\(arguments.query)" }
    }
}

final class CloudPauses: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Duration] = []
    func add(_ delay: Duration) { lock.withLock { all.append(delay) } }
    var delays: [Duration] { lock.withLock { all } }
}

final class CloudEmitted: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ModelStreamEvent] = []
    func add(_ event: ModelStreamEvent) { lock.withLock { events.append(event) } }
    var all: [ModelStreamEvent] { lock.withLock { events } }
    var texts: [String] { all.compactMap { if case .textSnapshot(let text) = $0 { text } else { nil } } }
}

let cloudPromptEntry = Transcript.Entry.prompt(.init(segments: [.text(.init(content: "Find it"))]))

func claudeModel(_ session: URLSession, key: String, ttl: CacheTTL = .fiveMinutes) -> AnthropicModel {
    AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: "claude-sonnet-5-5", ttl: ttl)
}

func openAIModel(_ session: URLSession, key: String, quirks: OpenAIQuirks = OpenAIQuirks()) -> OpenAIChatModel {
    OpenAIChatModel(transport: CloudTransport(session: session) { key }, modelID: "gpt-test", baseURL: URL(string: "https://llm.example.test/v1")!, quirks: quirks)
}

func responsesModel(_ session: URLSession, key: String, id: String = "gpt-6.1-sol", effort: Effort = .default) -> OpenAIResponsesModel {
    OpenAIResponsesModel(transport: CloudTransport(session: session) { key }, modelID: id, baseURL: URL(string: "https://api.openai.com/v1")!, effort: effort)
}

func geminiModel(_ session: URLSession, key: String) -> GoogleModel {
    GoogleModel(transport: CloudTransport(session: session) { key }, modelID: "gemini-4-argon")
}

func cloudLoop(_ model: some LanguageModel, tools: [any Tool], pauses: CloudPauses = CloudPauses(), budget: TurnBudget = TurnBudget(), context: ContextCompactor? = nil, _ emitted: CloudEmitted = CloudEmitted()) -> TurnLoop {
    TurnLoop(model: model, tools: tools, options: GenerationOptions(), reasons: true, budget: budget, context: context, pause: { pauses.add($0) }) { emitted.add($0) }
}

func runCloud(_ loop: TurnLoop, history: [Transcript.Entry] = []) async throws -> TurnLoop.Outcome {
    try await loop.run(history: history, prompt: Prompt("Find it"), promptEntry: cloudPromptEntry)
}

/// A loop whose rounds may not call tools, as the round that wraps up a spent budget is.
func toollessLoop(_ model: some LanguageModel, tools: [any Tool]) -> TurnLoop {
    var options = GenerationOptions()
    options.toolCallingMode = .disallowed
    return TurnLoop(model: model, tools: tools, options: options, reasons: true, pause: { _ in }) { _ in }
}

/// The first request one turn sends with `tools` on offer, where the loop may call them or not.
func firstBody<M: LanguageModel>(_ reply: [String], tools: [any Tool] = [CloudProbe()], allowsTools: Bool = true, _ make: (URLSession, String) -> M) async throws -> [String: Any] {
    let key = freshKey(), seen = Seen()
    let session = StubCloud.session(key: key) { request, body in seen.add(request, body); return StubCloud.Reply(chunks: reply) }
    let model = make(session, key)
    _ = try await runCloud(allowsTools ? cloudLoop(model, tools: tools) : toollessLoop(model, tools: tools))
    return try #require(seen.requests.first).body
}

func freshKey(_ prefix: String = "sk-ant-test-") -> String { prefix + UUID().uuidString }

/// A local model that answers one fixed line and counts its requests.
struct EchoModel: LanguageModel {
    var log = CloudSeenLog()
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling]) }
    var executorConfiguration: Executor.Configuration { .init(log: log) }
    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var log: CloudSeenLog }
        typealias Model = EchoModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }
        func respond(to request: LanguageModelExecutorGenerationRequest, model: EchoModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            configuration.log.bump()
            await channel.send(.response(entryID: "local", action: .appendText("Local says hi.", tokenCount: 1)))
        }
    }
}

final class CloudSeenLog: Hashable, @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
    static func == (a: CloudSeenLog, b: CloudSeenLog) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

func localBackend(_ model: EchoModel = EchoModel()) -> LocalBackend {
    LocalBackend(model: model, contextSize: 8_192, tokenCount: { _, _ in 0 })
}
