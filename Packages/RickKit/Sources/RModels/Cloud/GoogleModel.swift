import Foundation
import FoundationModels
import RChat

/// Gemini through `streamGenerateContent` with the user's own key. The key goes in a header, never the URL, so no error can echo it.
struct GoogleModel: LanguageModel {
    var transport: CloudTransport
    var modelID: String
    var effort = Effort.default
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling, .vision]) }
    var executorConfiguration: Executor.Configuration { .init(transport: transport, modelID: modelID, clock: TurnClockRef(), effort: effort) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var transport: CloudTransport; var modelID: String; var clock: TurnClockRef; var effort: Effort }
        typealias Model = GoogleModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        func respond(to request: LanguageModelExecutorGenerationRequest, model: GoogleModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let key = try configuration.transport.apiKey()
            var http = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(configuration.modelID):streamGenerateContent?alt=sse")!)
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: Self.body(request, model: configuration.modelID, effort: configuration.effort))
            for (name, value) in ["x-goog-api-key": key, "content-type": "application/json"] { http.setValue(value, forHTTPHeaderField: name) }

            let textID = UUID().uuidString, thoughtID = UUID().uuidString, callsID = UUID().uuidString
            try await configuration.transport.stream(http, key: key, clock: configuration.clock) { event in
                if let block = (event["promptFeedback"] as? [String: Any])?["blockReason"] as? String {
                    throw ChatError.modelDeclined("Gemini declined this request (\(block)). Rephrase it, or switch models.")
                }
                if let used = event["usageMetadata"] as? [String: Any] {
                    let cached = used["cachedContentTokenCount"] as? Int ?? 0
                    await channel.send(.response(action: .updateUsage(
                        input: .init(totalTokenCount: used["promptTokenCount"] as? Int ?? 0, cachedTokenCount: cached),
                        output: .init(totalTokenCount: (used["candidatesTokenCount"] as? Int ?? 0) + (used["thoughtsTokenCount"] as? Int ?? 0), reasoningTokenCount: used["thoughtsTokenCount"] as? Int ?? 0))))
                }
                guard let candidate = (event["candidates"] as? [[String: Any]])?.first else { return }
                for part in (candidate["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? [] {
                    if let call = part["functionCall"] as? [String: Any] {
                        let id = UUID().uuidString, name = call["name"] as? String ?? ""
                        let arguments = String(data: (try? JSONSerialization.data(withJSONObject: call["args"] ?? [String: Any]())) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments(arguments, tokenCount: 0))))
                        if let signature = part["thoughtSignature"] as? String {
                            await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .updateMetadata(["thoughtSignature": signature]))))
                        }
                    } else if let text = part["text"] as? String {
                        if part["thought"] as? Bool == true { await channel.send(.reasoning(entryID: thoughtID, action: .appendText(text, tokenCount: 0))) }
                        else { await channel.send(.response(entryID: textID, action: .appendText(text, tokenCount: 0))) }
                    }
                }
                switch candidate["finishReason"] as? String {
                case nil, "STOP", "MAX_TOKENS", "FINISH_REASON_UNSPECIFIED": break
                case "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "TOO_MANY_TOOL_CALLS", "MALFORMED_RESPONSE":
                    throw HTTPFailure(status: 502, message: "Gemini sent a malformed tool call.")
                case "MISSING_THOUGHT_SIGNATURE":
                    throw HTTPFailure(status: 400, message: "Gemini rejected the tool history because a thought signature was missing.")
                case let reason?:
                    throw ChatError.modelDeclined("Gemini stopped this reply (\(reason)). Rephrase the request, or switch models.")
                }
            }
        }

        /// The request for one model round. Function results go back by tool name in the order the calls were made, each call
        /// with the thought signature Gemini attached to it, which its tool turns require.
        static func body(_ request: LanguageModelExecutorGenerationRequest, model: String = "", effort: Effort = .default) -> [String: Any] {
            var system: [String] = [], contents: [(role: String, parts: [[String: Any]])] = []
            func add(_ role: String, _ parts: [[String: Any]]) {
                guard !parts.isEmpty else { return }
                if contents.last?.role == role { contents[contents.count - 1].parts += parts } else { contents.append((role, parts)) }
            }
            func parts(_ segments: [Transcript.Segment]) -> [[String: Any]] {
                Wire.blocks(segments, limits: limits).map {
                    switch $0 {
                    case .text(let text): ["text": text]
                    case .image(let image): ["inlineData": ["mimeType": image.mediaType, "data": image.base64]]
                    }
                }
            }
            let limits = ImageLimits.google(images: Wire.imageCount(request.transcript))
            for entry in request.transcript {
                switch entry {
                case .instructions(let item): system.append(Wire.text(item.segments))
                case .prompt(let item): add("user", parts(item.segments))
                case .response(let item): add("model", parts(item.segments).filter { $0["text"] != nil })
                case .toolCalls(let calls):
                    add("model", calls.map { call in
                        var part: [String: Any] = ["functionCall": ["name": call.toolName, "args": Wire.object(call.arguments)]]
                        if let signature = try? call.metadata["thoughtSignature"]?.value(String.self) { part["thoughtSignature"] = signature }
                        return part
                    })
                case .toolOutput(let item): add("user", [["functionResponse": ["name": item.toolName, "response": ["result": Wire.text(item.segments)]]]])
                case .reasoning, .data: break
                @unknown default: break
                }
            }
            if contents.first?.role == "model" { contents.insert(("user", [["text": "(The conversation so far was shortened.)"]]), at: 0) }
            var config: [String: Any] = ["maxOutputTokens": request.generationOptions.maximumResponseTokens ?? ModelRouter.cloudReplyTokens]
            config["thinkingConfig"] = effort.geminiThinking(model: model)
            var body: [String: Any] = [
                "contents": contents.map { ["role": $0.role, "parts": $0.parts] },
                "generationConfig": config,
            ]
            if !system.isEmpty { body["systemInstruction"] = ["parts": [["text": system.joined(separator: "\n\n")]]] }
            if !request.enabledToolDefinitions.isEmpty {
                body["tools"] = [["functionDeclarations": request.enabledToolDefinitions.map { ["name": $0.name, "description": $0.description, "parametersJsonSchema": Wire.schema($0)] }]]
            }
            return body
        }
    }
}
