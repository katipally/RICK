import Foundation
import FoundationModels
import os
@testable import RChat
@testable import RModels

/// Answers cloud requests from a closure, keyed by the fake API key in the request, so tests can run side by side with no network.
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
        let key = request.value(forHTTPHeaderField: "x-api-key") ?? request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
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
final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [(request: URLRequest, body: [String: Any])] = []
    func add(_ request: URLRequest, _ body: Data) { lock.withLock { all.append((request, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])) } }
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
    sse([["candidates": [["content": ["role": "model", "parts": [["functionCall": ["name": name, "args": args], "thoughtSignature": signature]]]]]]])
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

func claudeModel(_ session: URLSession, key: String) -> AnthropicModel {
    AnthropicModel(transport: CloudTransport(session: session) { key }, modelID: "claude-sonnet-5-5")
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
