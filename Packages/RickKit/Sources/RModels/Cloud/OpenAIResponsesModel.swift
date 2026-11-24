import Foundation
import FoundationModels
import RChat

/// OpenAI's Responses API with the user's own key, for the models that take tool calls only there. Streams text, reasoning summaries and tool calls into a `LanguageModelSession`.
/// Nothing is stored on OpenAI's side, so a tool-using turn sends its reasoning back as encrypted items. Source: platform.openai.com Responses API reference, not rechecked for this write.
struct OpenAIResponsesModel: LanguageModel {
    var transport: CloudTransport
    var modelID: String
    /// The API root, such as `https://api.openai.com/v1`; requests go to `responses` under it.
    var baseURL: URL
    var effort = Effort.default
    /// False for a model known to read text only, so a turn with images is routed elsewhere instead of failing here.
    var vision = true
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities(vision ? [.toolCalling, .reasoning, .vision, .guidedGeneration] : [.toolCalling, .reasoning, .guidedGeneration]) }
    var executorConfiguration: Executor.Configuration { .init(transport: transport, modelID: modelID, baseURL: baseURL, clock: TurnClockRef(), effort: effort, vision: vision) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var transport: CloudTransport; var modelID: String; var baseURL: URL; var clock: TurnClockRef; var effort: Effort; var vision: Bool }
        typealias Model = OpenAIResponsesModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        func respond(to request: LanguageModelExecutorGenerationRequest, model: OpenAIResponsesModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let key = try configuration.transport.apiKey()
            var http = URLRequest(url: configuration.baseURL.appending(components: "responses"))
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: Self.body(request, model: configuration.modelID, effort: configuration.effort, vision: configuration.vision, cacheKey: configuration.baseURL.host() == "api.openai.com"), options: .sortedKeys)
            http.setValue("application/json", forHTTPHeaderField: "content-type")
            if !key.isEmpty { http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }

            enum Item { case reasoning(entryID: String), call(id: String, name: String, sent: Int) }
            var items: [String: Item] = [:], wrote = false, completed = false, spent: TurnUsage?
            defer { if let spent { configuration.clock.clock?.record(spent) } }
            let textID = UUID().uuidString, callsID = UUID().uuidString
            try await configuration.transport.stream(http, key: key, clock: configuration.clock) { event in
                let type = event["type"] as? String ?? ""
                let itemID = event["item_id"] as? String ?? ""
                func sendArguments(_ id: String, _ name: String, _ piece: String) async {
                    await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments(piece, tokenCount: 0))))
                }
                // A call is opened by its `added` item; `done` events only complete what the deltas did not already carry.
                func open(_ item: [String: Any]) async {
                    guard let slot = item["id"] as? String else { return }
                    switch item["type"] as? String {
                    case "function_call":
                        let id = item["call_id"] as? String ?? slot, name = item["name"] as? String ?? ""
                        items[slot] = .call(id: id, name: name, sent: 0)
                        await sendArguments(id, name, "")
                    case "reasoning":
                        let id = UUID().uuidString
                        items[slot] = .reasoning(entryID: id)
                        await channel.send(.reasoning(entryID: id, action: .appendText("", tokenCount: 0)))
                    default: break
                    }
                }
                func complete(_ slot: String, arguments: String?) async {
                    guard case .call(let id, let name, let sent)? = items[slot] else { return }
                    let rest = sent == 0 ? (arguments.flatMap { $0.isEmpty ? nil : $0 } ?? "{}") : ""
                    items[slot] = .call(id: id, name: name, sent: sent + rest.utf8.count)
                    if !rest.isEmpty { await sendArguments(id, name, rest) }
                }
                switch type {
                case "response.output_text.delta":
                    if let text = event["delta"] as? String, !text.isEmpty { wrote = true; await channel.send(.response(entryID: textID, action: .appendText(text, tokenCount: 1))) }
                case "response.reasoning_summary_text.delta":
                    if items[itemID] == nil { await open(["id": itemID, "type": "reasoning"]) }
                    if case .reasoning(let id)? = items[itemID], let text = event["delta"] as? String, !text.isEmpty { await channel.send(.reasoning(entryID: id, action: .appendText(text, tokenCount: 1))) }
                case "response.output_item.added":
                    await open(event["item"] as? [String: Any] ?? [:])
                case "response.function_call_arguments.delta":
                    guard case .call(let id, let name, let sent)? = items[itemID], let piece = event["delta"] as? String else { return }
                    items[itemID] = .call(id: id, name: name, sent: sent + piece.utf8.count)
                    await sendArguments(id, name, piece)
                case "response.function_call_arguments.done":
                    await complete(itemID, arguments: event["arguments"] as? String)
                case "response.output_item.done":
                    let item = event["item"] as? [String: Any] ?? [:], slot = item["id"] as? String ?? ""
                    if items[slot] == nil { await open(item) }
                    switch item["type"] as? String {
                    case "function_call": await complete(slot, arguments: item["arguments"] as? String)
                    case "reasoning":
                        if case .reasoning(let id)? = items[slot], let encrypted = item["encrypted_content"] as? String,
                           let data = try? JSONSerialization.data(withJSONObject: ["id": slot, "encrypted_content": encrypted], options: .sortedKeys) {
                            await channel.send(.reasoning(entryID: id, action: .updateSignature(data, tokenCount: 0)))
                        }
                    default: break
                    }
                case "response.refusal.done":
                    if let refusal = event["refusal"] as? String, !refusal.isEmpty { throw ChatError.modelDeclined(refusal) }
                case "response.completed", "response.incomplete":
                    completed = true
                    let response = event["response"] as? [String: Any] ?? [:]
                    if let used = response["usage"] as? [String: Any] {
                        let cached = (used["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
                        let thought = (used["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int ?? 0
                        spent = TurnUsage(input: max((used["input_tokens"] as? Int ?? 0) - cached, 0), cacheRead: cached, output: used["output_tokens"] as? Int ?? 0)
                        await channel.send(.response(action: .updateUsage(
                            input: .init(totalTokenCount: used["input_tokens"] as? Int ?? 0, cachedTokenCount: cached),
                            output: .init(totalTokenCount: used["output_tokens"] as? Int ?? 0, reasoningTokenCount: thought))))
                    }
                    if (response["incomplete_details"] as? [String: Any])?["reason"] as? String == "max_output_tokens" {
                        if items.values.contains(where: { if case .call = $0 { true } else { false } }) { throw Wire.cutOffInToolCall }
                        await Wire.noteCutOff(channel, after: textID, hadText: wrote)
                    }
                    if (response["incomplete_details"] as? [String: Any])?["reason"] as? String == "content_filter" {
                        throw ChatError.modelDeclined(String(localized: "The provider's content filter stopped this reply. Rephrase the request, or switch models.", bundle: .module, comment: "Chat error banner"))
                    }
                case "response.failed":
                    throw Self.failure(((event["response"] as? [String: Any])?["error"] as? [String: Any]) ?? [:], key: key)
                case "error":
                    throw Self.failure(event, key: key)
                default: break
                }
            }
            // A stream that ends before the model said it was done is a cut connection, not a short answer.
            guard completed else { throw URLError(.networkConnectionLost) }
        }

        /// An error inside a 200 stream, as the status it would have had outside one. An overflow keeps words the chat layer recognises, whatever the server wrote.
        static func failure(_ fields: [String: Any], key: String) -> HTTPFailure {
            let code = fields["code"] as? String ?? fields["type"] as? String
            var message = fields["message"] as? String ?? ""
            let tooLong = code == "context_length_exceeded" || code == "invalid_prompt" && ["too long", "too many tokens", "token", "context"].contains(where: message.localizedCaseInsensitiveContains)
            if tooLong && !["context length", "context window"].contains(where: message.localizedCaseInsensitiveContains) { message = "Context length exceeded. \(message)" }
            let status = switch code {
            case "invalid_api_key", "authentication_error": 401
            case "rate_limit_exceeded", "insufficient_quota": 429
            case "context_length_exceeded", "invalid_prompt", "invalid_request_error", "invalid_image", "invalid_image_format", "invalid_base64_image": 400
            default: 500
            }
            return HTTPFailure(status: status, message: CloudTransport.scrub(message, key: key))
        }

        /// The Responses request for one model round. Reasoning is replayed only for the latest tool-using turn, from the encrypted item the stream carried in the entry's signature.
        /// A function result holds text only, so a picture in a tool result follows the round's results as a user message, and is left out without `vision`.
        static func body(_ request: LanguageModelExecutorGenerationRequest, model: String, effort: Effort = .default, vision: Bool = true, cacheKey: Bool = false) throws -> [String: Any] {
            var system: [String] = [], input: [[String: Any]] = [], pictures: [[String: Any]] = []
            func parts(_ segments: [Transcript.Segment], text: String) -> [[String: Any]] {
                Wire.blocks(segments, limits: .openAI).map {
                    switch $0 {
                    case .text(let content): ["type": text, "text": content]
                    case .image(let image): ["type": "input_image", "image_url": "data:\(image.mediaType);base64,\(image.base64)"]
                    }
                }
            }
            func addPictures() {
                if !pictures.isEmpty { input.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": "Picture from the tool result above."]] + pictures]) }
                pictures = []
            }
            let lastPrompt = request.transcript.lastIndex { if case .prompt = $0 { true } else { false } } ?? -1
            for (position, entry) in request.transcript.enumerated() {
                if case .toolOutput = entry {} else { addPictures() }
                switch entry {
                case .instructions(let item): system.append(Wire.text(item.segments))
                case .prompt(let item):
                    let content = parts(item.segments, text: "input_text")
                    if !content.isEmpty { input.append(["type": "message", "role": "user", "content": content]) }
                case .response(let item):
                    let text = Wire.text(item.segments)
                    if !text.isEmpty { input.append(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]) }
                case .reasoning(let item):
                    if position > lastPrompt, let data = item.signature, var replay = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                        replay["type"] = "reasoning"
                        replay["summary"] = [Any]()
                        input.append(replay)
                    }
                case .toolCalls(let calls):
                    input += calls.map { ["type": "function_call", "call_id": id($0.id), "name": $0.toolName, "arguments": Wire.arguments($0.arguments)] }
                case .toolOutput(let item):
                    let text = Wire.text(item.segments)
                    input.append(["type": "function_call_output", "call_id": id(item.id), "output": text.isEmpty ? "(no output)" : text])
                    if vision { pictures += parts(item.segments.filter { if case .attachment = $0 { true } else { false } }, text: "input_text") }
                case .data: break
                @unknown default: break
                }
            }
            addPictures()
            if input.first?["role"] as? String != "user" { input.insert(["type": "message", "role": "user", "content": [["type": "input_text", "text": "(The conversation so far was shortened.)"]]], at: 0) }
            var body: [String: Any] = ["model": model, "stream": true, "store": false, "include": ["reasoning.encrypted_content"], "input": input,
                                       "max_output_tokens": request.generationOptions.maximumResponseTokens ?? ModelRouter.cloudReplyTokens]
            if !system.isEmpty { body["instructions"] = system.joined(separator: "\n\n") }
            // Only api.openai.com is known to take it; another server that speaks Responses may refuse an unknown field.
            if cacheKey, !system.isEmpty { body["prompt_cache_key"] = Wire.cacheKey(system) }
            if let level = effort.chatValue(model: model) { body["reasoning"] = ["effort": level, "summary": "auto"] }
            if let schema = request.schema {
                body["text"] = ["format": ["type": "json_schema", "name": "reply", "strict": true, "schema": try OpenAIChatModel.Executor.strictReply(schema)]]
            }
            if !request.enabledToolDefinitions.isEmpty {
                body["tools"] = try request.enabledToolDefinitions.map { ["type": "function", "name": $0.name, "description": $0.description, "parameters": try Wire.schema($0), "strict": false] }
                if request.generationOptions.toolCallingMode == .disallowed { body["tool_choice"] = "none" }
            }
            return body
        }

        /// Tool ids may hold only letters, digits, `_` and `-`; another model's ids are mapped the same way on the call and on its result.
        private static func id(_ raw: String) -> String { raw.replacing(/[^A-Za-z0-9_\-]/, with: "_") }
    }
}
