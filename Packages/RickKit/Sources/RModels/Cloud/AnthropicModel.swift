import Foundation
import FoundationModels
import RChat

/// Claude through the Messages API with the user's own key. Streams text, thinking and tool calls into a `LanguageModelSession`.
struct AnthropicModel: LanguageModel {
    static let version = "2026-10-21"
    var transport: CloudTransport
    var modelID: String
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling, .reasoning, .vision]) }
    var executorConfiguration: Executor.Configuration { .init(transport: transport, modelID: modelID, clock: TurnClockRef()) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var transport: CloudTransport; var modelID: String; var clock: TurnClockRef }
        typealias Model = AnthropicModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        func respond(to request: LanguageModelExecutorGenerationRequest, model: AnthropicModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let key = try configuration.transport.apiKey()
            var http = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: Self.body(request, model: configuration.modelID))
            for (name, value) in ["x-api-key": key, "anthropic-version": AnthropicModel.version, "content-type": "application/json"] { http.setValue(value, forHTTPHeaderField: name) }

            enum Block { case text(String), thinking(String), tool(id: String, name: String, sent: Int) }
            var blocks: [Int: Block] = [:]
            var input = LanguageModelExecutorGenerationChannel.Usage.Input(totalTokenCount: 0, cachedTokenCount: 0), output = 0
            let callsID = UUID().uuidString
            func usage() -> LanguageModelExecutorGenerationChannel.Response.Action {
                .updateUsage(input: input, output: .init(totalTokenCount: output, reasoningTokenCount: 0))
            }
            try await configuration.transport.stream(http, key: key, clock: configuration.clock) { event in
                let index = event["index"] as? Int ?? 0
                switch event["type"] as? String {
                case "message_start":
                    let used = (event["message"] as? [String: Any])?["usage"] as? [String: Any]
                    let cached = used?["cache_read_input_tokens"] as? Int ?? 0
                    input = .init(totalTokenCount: (used?["input_tokens"] as? Int ?? 0) + cached, cachedTokenCount: cached)
                    await channel.send(.response(action: usage()))
                case "content_block_start":
                    let block = event["content_block"] as? [String: Any] ?? [:]
                    switch block["type"] as? String {
                    case "text": blocks[index] = .text(UUID().uuidString)
                    case "thinking":
                        let id = UUID().uuidString
                        blocks[index] = .thinking(id)
                        await channel.send(.reasoning(entryID: id, action: .appendText("", tokenCount: 0)))
                    case "tool_use":
                        let id = block["id"] as? String ?? UUID().uuidString, name = block["name"] as? String ?? ""
                        blocks[index] = .tool(id: id, name: name, sent: 0)
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments("", tokenCount: 0))))
                    default: break
                    }
                case "content_block_delta":
                    let delta = event["delta"] as? [String: Any] ?? [:]
                    switch (blocks[index], delta["type"] as? String) {
                    case (.text(let id)?, "text_delta"): await channel.send(.response(entryID: id, action: .appendText(delta["text"] as? String ?? "", tokenCount: 0)))
                    case (.thinking(let id)?, "thinking_delta"): await channel.send(.reasoning(entryID: id, action: .appendText(delta["thinking"] as? String ?? "", tokenCount: 0)))
                    case (.thinking(let id)?, "signature_delta"): await channel.send(.reasoning(entryID: id, action: .updateSignature(Data((delta["signature"] as? String ?? "").utf8), tokenCount: 0)))
                    case (.tool(let id, let name, let sent)?, "input_json_delta"):
                        let piece = delta["partial_json"] as? String ?? ""
                        blocks[index] = .tool(id: id, name: name, sent: sent + piece.utf8.count)
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments(piece, tokenCount: 0))))
                    default: break
                    }
                case "content_block_stop":
                    if case .tool(let id, let name, 0)? = blocks[index] { await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments("{}", tokenCount: 0)))) }
                case "message_delta":
                    output = (event["usage"] as? [String: Any])?["output_tokens"] as? Int ?? output
                    await channel.send(.response(action: usage()))
                    if (event["delta"] as? [String: Any])?["stop_reason"] as? String == "refusal" { throw ChatError.modelDeclined("Claude declined this request. Rephrase it, or switch models.") }
                case "error":
                    throw CloudTransport.failure(inStream: event["error"] as? [String: Any] ?? [:], key: key)
                default: break
                }
            }
        }

        /// The Messages request for one model round. Only the latest tool-using turn replays its thinking, which the API requires there
        /// and ignores elsewhere, so a compacted history never carries a block the provider has not seen in that position.
        static func body(_ request: LanguageModelExecutorGenerationRequest, model: String) -> [String: Any] {
            var system: [String] = [], messages: [(role: String, content: [[String: Any]])] = []
            func add(_ role: String, _ blocks: [[String: Any]]) {
                guard !blocks.isEmpty else { return }
                if messages.last?.role == role { messages[messages.count - 1].content += blocks } else { messages.append((role, blocks)) }
            }
            func parts(_ segments: [Transcript.Segment]) -> [[String: Any]] {
                let text = Wire.text(segments)
                return Wire.images(segments).map { ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": $0]] }
                    + (text.allSatisfy(\.isWhitespace) ? [] : [["type": "text", "text": text]])
            }
            let lastPrompt = request.transcript.lastIndex { if case .prompt = $0 { true } else { false } } ?? -1
            for (position, entry) in request.transcript.enumerated() {
                switch entry {
                case .instructions(let item): system.append(Wire.text(item.segments))
                case .prompt(let item): add("user", parts(item.segments))
                case .response(let item): add("assistant", parts(item.segments).filter { $0["type"] as? String == "text" })
                case .reasoning(let item):
                    if position > lastPrompt, let signature = item.signature.flatMap({ String(data: $0, encoding: .utf8) }) {
                        add("assistant", [["type": "thinking", "thinking": Wire.text(item.segments), "signature": signature]])
                    }
                case .toolCalls(let calls): add("assistant", calls.map { ["type": "tool_use", "id": id($0.id), "name": $0.toolName, "input": Wire.object($0.arguments)] })
                case .toolOutput(let item):
                    let text = Wire.text(item.segments)
                    add("user", [["type": "tool_result", "tool_use_id": id(item.id), "content": text.isEmpty ? "(no output)" : text]])
                @unknown default: break
                }
            }
            if messages.first?.role == "assistant" { messages.insert(("user", [["type": "text", "text": "(The conversation so far was shortened.)"]]), at: 0) }
            var body: [String: Any] = [
                "model": model, "stream": true,
                "max_tokens": request.generationOptions.maximumResponseTokens ?? 16_000,
                "messages": messages.map { ["role": $0.role, "content": $0.content] },
                "thinking": ["type": "adaptive", "display": "summarized"],
            ]
            if !system.isEmpty { body["system"] = system.joined(separator: "\n\n") }
            if !request.enabledToolDefinitions.isEmpty {
                body["tools"] = request.enabledToolDefinitions.map { ["name": $0.name, "description": $0.description, "input_schema": Wire.schema($0)] }
            }
            return body
        }

        /// Tool ids may hold only letters, digits, `_` and `-`; another model's ids are mapped the same way on the call and on its result.
        private static func id(_ raw: String) -> String { raw.replacing(/[^A-Za-z0-9_\-]/, with: "_") }
    }
}
