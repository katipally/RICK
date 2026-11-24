import Foundation
import FoundationModels
import RChat

/// Gemini through `streamGenerateContent` with the user's own key. The key goes in a header, never the URL, so no error can echo it.
struct GoogleModel: LanguageModel {
    var transport: CloudTransport
    var modelID: String
    var effort = Effort.default
    var learned = LearnedQuirks()
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities(ModelCatalog.traits(.google, modelID).images == true ? [.toolCalling, .vision, .guidedGeneration] : [.toolCalling, .guidedGeneration]) }
    var executorConfiguration: Executor.Configuration { .init(transport: transport, modelID: modelID, clock: TurnClockRef(), effort: effort, learned: learned) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var transport: CloudTransport; var modelID: String; var clock: TurnClockRef; var effort: Effort; var learned: LearnedQuirks }
        typealias Model = GoogleModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        /// A 400 that names thinking is answered once by asking again without `thinkingConfig`, and the refusal is remembered for the model.
        func respond(to request: LanguageModelExecutorGenerationRequest, model: GoogleModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let learned = configuration.learned, base = CloudProvider.google.defaultBaseURL!, id = configuration.modelID
            var quirks = learned.quirks(base, id, default: OpenAIQuirks())
            while true {
                let effort: Effort = quirks.refusedEfforts.contains(configuration.effort) ? .default : configuration.effort
                do { return try await send(request, effort: effort, streamingInto: channel) }
                catch let failure as HTTPFailure where failure.status == 400 && effort != .default && failure.message.localizedCaseInsensitiveContains("thinking") {
                    quirks.refusedEfforts.insert(configuration.effort)
                    learned.remember(quirks, base, id)
                }
            }
        }

        private func send(_ request: LanguageModelExecutorGenerationRequest, effort: Effort, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let key = try configuration.transport.apiKey()
            var http = URLRequest(url: CloudProvider.google.defaultBaseURL!.appending(components: "v1beta", "models", "\(configuration.modelID):streamGenerateContent").appending(queryItems: [URLQueryItem(name: "alt", value: "sse")]))
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: Self.body(request, model: configuration.modelID, effort: effort, vision: ModelCatalog.traits(.google, configuration.modelID).images == true), options: .sortedKeys)
            for (name, value) in ["x-goog-api-key": key, "content-type": "application/json"] { http.setValue(value, forHTTPHeaderField: name) }

            let textID = UUID().uuidString, thoughtID = UUID().uuidString, callsID = UUID().uuidString
            var called = false, wrote = false, completed = false, spent: TurnUsage?
            defer { if let spent { configuration.clock.clock?.record(spent) } }
            try await configuration.transport.stream(http, key: key, clock: configuration.clock) { event in
                if let block = (event["promptFeedback"] as? [String: Any])?["blockReason"] as? String {
                    throw ChatError.modelDeclined(String(localized: "Gemini declined this request (\(block)). Rephrase it, or switch models.", bundle: .module, comment: "Chat error banner"))
                }
                if let used = event["usageMetadata"] as? [String: Any] {
                    let cached = used["cachedContentTokenCount"] as? Int ?? 0
                    // Every chunk repeats the running total, so the last one stands.
                    spent = TurnUsage(input: max((used["promptTokenCount"] as? Int ?? 0) - cached, 0), cacheRead: cached, output: (used["candidatesTokenCount"] as? Int ?? 0) + (used["thoughtsTokenCount"] as? Int ?? 0))
                    await channel.send(.response(action: .updateUsage(
                        input: .init(totalTokenCount: used["promptTokenCount"] as? Int ?? 0, cachedTokenCount: cached),
                        output: .init(totalTokenCount: (used["candidatesTokenCount"] as? Int ?? 0) + (used["thoughtsTokenCount"] as? Int ?? 0), reasoningTokenCount: used["thoughtsTokenCount"] as? Int ?? 0))))
                }
                guard let candidate = (event["candidates"] as? [[String: Any]])?.first else { return }
                for part in (candidate["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? [] {
                    if let call = part["functionCall"] as? [String: Any] {
                        called = true
                        let id = UUID().uuidString, name = call["name"] as? String ?? ""
                        let args = call["args"] ?? [String: Any]()
                        guard JSONSerialization.isValidJSONObject(args) else { throw HTTPFailure(status: 502, message: "Gemini sent arguments for \(name) that are not a JSON object.") }
                        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments(arguments, tokenCount: 0))))
                        if let signature = part["thoughtSignature"] as? String {
                            await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .updateMetadata([Replay.thoughtSignatureKey: signature]))))
                        }
                    } else if let text = part["text"] as? String {
                        if part["thought"] as? Bool == true { await channel.send(.reasoning(entryID: thoughtID, action: .appendText(text, tokenCount: 1))) }
                        else {
                            wrote = true
                            await channel.send(.response(entryID: textID, action: .appendText(text, tokenCount: 1)))
                            if let signature = part["thoughtSignature"] as? String { await channel.send(.response(entryID: textID, action: .updateMetadata([Replay.thoughtSignatureKey: signature]))) }
                        }
                    }
                }
                if let reason = candidate["finishReason"] as? String, reason != "FINISH_REASON_UNSPECIFIED" { completed = true }
                switch candidate["finishReason"] as? String {
                case nil, "STOP", "FINISH_REASON_UNSPECIFIED": break
                case "MAX_TOKENS":
                    if called { throw Wire.cutOffInToolCall }
                    await Wire.noteCutOff(channel, after: textID, hadText: wrote)
                case "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "TOO_MANY_TOOL_CALLS", "MALFORMED_RESPONSE":
                    throw HTTPFailure(status: 502, message: "Gemini sent a malformed tool call.")
                case "MISSING_THOUGHT_SIGNATURE":
                    throw HTTPFailure(status: 400, message: "Gemini rejected the tool history because a thought signature was missing.")
                case let reason?:
                    throw ChatError.modelDeclined(String(localized: "Gemini stopped this reply (\(reason)). Rephrase the request, or switch models.", bundle: .module, comment: "Chat error banner"))
                }
            }
            // A stream that ends before the model said it was done is a cut connection, not a short answer.
            guard completed else { throw URLError(.networkConnectionLost) }
        }

        /// The request for one model round. Function results go back by tool name in the order the calls were made, each call
        /// with the thought signature Gemini attached to it, which its tool turns require, and a reply's text with the one it came with. A failed call's result goes under `error`, the key Gemini reads as a failure. A tool's pictures travel as `functionResponse.parts`
        /// that the result names with `$ref`, which Gemini 3 and later read; without `vision` the tool's text stands alone.
        static func body(_ request: LanguageModelExecutorGenerationRequest, model: String = "", effort: Effort = .default, vision: Bool = true) throws -> [String: Any] {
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
                case .response(let item):
                    var texts = parts(item.segments).filter { $0["text"] != nil }
                    if let signature = try? item.metadata[Replay.thoughtSignatureKey]?.value(String.self), !texts.isEmpty { texts[texts.count - 1]["thoughtSignature"] = signature }
                    add("model", texts)
                case .toolCalls(let calls):
                    add("model", try calls.map { call in
                        var part: [String: Any] = ["functionCall": ["name": call.toolName, "args": try Wire.object(call.arguments)]]
                        if let signature = try? call.metadata[Replay.thoughtSignatureKey]?.value(String.self) { part["thoughtSignature"] = signature }
                        return part
                    })
                case .toolOutput(let item):
                    var response: [String: Any] = [(item.failed ? "error" : "result"): Wire.text(item.segments)], shown: [[String: Any]] = []
                    for (index, blob) in (vision ? parts(item.segments).compactMap { $0["inlineData"] as? [String: Any] } : []).enumerated() {
                        let name = "image-\(index + 1)"
                        response[name] = ["$ref": name]
                        shown.append(["inlineData": blob.merging(["displayName": name]) { $1 }])
                    }
                    var result: [String: Any] = ["name": item.toolName, "response": response]
                    if !shown.isEmpty { result["parts"] = shown }
                    add("user", [["functionResponse": result]])
                case .reasoning, .data: break
                @unknown default: break
                }
            }
            if contents.first?.role == "model" { contents.insert(("user", [["text": "(The conversation so far was shortened.)"]]), at: 0) }
            var config: [String: Any] = ["maxOutputTokens": request.generationOptions.maximumResponseTokens ?? ModelRouter.cloudReplyTokens]
            config["thinkingConfig"] = effort.geminiThinking(model: model)
            if let schema = request.schema {
                config["responseMimeType"] = "application/json"
                config["responseJsonSchema"] = try Wire.replySchema(schema, limited: true)
            }
            var body: [String: Any] = [
                "contents": contents.map { ["role": $0.role, "parts": $0.parts] },
                "generationConfig": config,
            ]
            if !system.isEmpty { body["systemInstruction"] = ["parts": [["text": system.joined(separator: "\n\n")]]] }
            if !request.enabledToolDefinitions.isEmpty {
                body["tools"] = [["functionDeclarations": try request.enabledToolDefinitions.map { ["name": $0.name, "description": $0.description, "parametersJsonSchema": try Wire.schema($0)] }]]
                if request.generationOptions.toolCallingMode == .disallowed { body["toolConfig"] = ["functionCallingConfig": ["mode": "NONE"]] }
            }
            return body
        }
    }
}
