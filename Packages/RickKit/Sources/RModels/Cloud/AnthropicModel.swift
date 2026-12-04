import Foundation
import FoundationModels
import RChat
import RHome
import os

/// What differs between Anthropic's Messages API and a server that copies it.
enum AnthropicDialect: Hashable, Sendable {
    case anthropic
    /// MiniMax's copy: a bearer key, no API version or beta headers, and `adaptive` thinking on M3, which stays off unless asked (M3.1-Flash and the M2 ones always think). M3 and M3.1-Flash read images. Source: platform.minimax.io Messages API, 2026-11-02.
    case minimax

    var provider: CloudProvider { self == .minimax ? .minimax : .anthropic }

    func authenticate(_ http: inout URLRequest, key: String) {
        switch self {
        case .anthropic: for (name, value) in ["x-api-key": key, "anthropic-version": AnthropicModel.version] { http.setValue(value, forHTTPHeaderField: name) }
        // The models list answers to x-api-key alone, and the docs say Authorization wins when both are sent.
        case .minimax: for (name, value) in ["Authorization": "Bearer \(key)", "x-api-key": key] { http.setValue(value, forHTTPHeaderField: name) }
        }
    }

    func thinking(model: String, dropMismatched: Bool, effort: Effort = .default) -> [String: Any]? {
        switch self {
        case .anthropic:
            // Sonnet 5.5 refuses `disabled`; `between_tools` is its lowest setting. Source: platform.claude.com thinking, 2026-11-02.
            if effort == .off { return ["type": ModelCatalog.traits(.anthropic, model).cannotDisableThinking ? "between_tools" : "disabled"] }
            var thinking: [String: Any] = ["type": "adaptive", "display": "summarized"]
            if dropMismatched { thinking["block_binding"] = ["prefix_mismatch_behavior": "drop_block"] }
            return thinking
        case .minimax: return ModelCatalog.traits(.minimax, model).efforts.isEmpty || effort == .default ? nil : ["type": effort == .off ? "disabled" : "adaptive"]
        }
    }
}

/// How long a cache breakpoint is kept. A write costs 2x the base input price for an hour instead of 1.25x for 5 minutes, and a read 0.1x either way, so an hour pays only for what stays the same
/// for the whole conversation. A longer TTL must precede a shorter one, which tools, system, messages already is. No beta header. Source: platform.claude.com prompt-caching, 2026-11-06.
/// MiniMax's copy does not document `ttl`, so it keeps the default.
enum CacheTTL: Sendable {
    case fiveMinutes, hour
    var marker: [String: String] { self == .hour ? ["type": "ephemeral", "ttl": "1h"] : ["type": "ephemeral"] }
}

/// Claude through the Messages API with the user's own key. Streams text, thinking and tool calls into a `LanguageModelSession`.
struct AnthropicModel: LanguageModel {
    static let version = "2026-10-21"
    /// Lets a request say what to do with a thinking block that the API no longer accepts. Source: platform.claude.com thinking-troubleshooting, 2026-11-01.
    static let bindingBeta = "thinking-binding-controls-2026-08-01"
    /// Starts the signature of an entry that holds a `redacted_thinking` block, which has a `data` field and no text. Base64 signatures never hold a colon.
    static let redactedMark = "redacted_thinking:"
    static let serverMark = ServerBlock.mark
    /// Anthropic's own search over the tools sent with `defer_loading`. The names it finds load as `tool_reference` blocks inline in the reply, so the tools block stays the same bytes and the cache holds. Source: platform.claude.com tool-search-tool, 2026-11-18.
    static var nativeSearch: [String: Any] { ["type": "tool_search_tool_bm25_20251119", "name": "tool_search_tool_bm25"] }
    private static let core = Set(ToolDeferral.cloud)
    var transport: CloudTransport
    var modelID: String
    /// The API root; requests go to `v1/messages` under it.
    var baseURL = URL(string: "https://api.anthropic.com")!
    var dialect = AnthropicDialect.anthropic
    var capabilities: LanguageModelCapabilities {
        var set: [LanguageModelCapabilities.Capability] = [.reasoning]
        if ModelCatalog.traits(dialect.provider, modelID).tools != false { set.append(.toolCalling) }
        if dialect == .anthropic { set.append(.guidedGeneration) }
        if ModelCatalog.traits(dialect.provider, modelID).images == true { set.append(.vision) }
        return LanguageModelCapabilities(set)
    }
    var binding = ThinkingBinding()
    var effort = Effort.default
    /// How long the tools and system prompt are kept: an hour pays only where they stay the same for the whole conversation.
    var ttl = CacheTTL.fiveMinutes
    /// False sends every tool in full. The phone's set is small and has no `find`, so nothing there should wait behind the search.
    var defers = true
    var executorConfiguration: Executor.Configuration { .init(transport: transport, modelID: modelID, baseURL: baseURL, dialect: dialect, clock: TurnClockRef(), binding: binding, effort: effort, ttl: ttl, defers: defers) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var transport: CloudTransport; var modelID: String; var baseURL: URL; var dialect: AnthropicDialect; var clock: TurnClockRef; var binding: ThinkingBinding; var effort: Effort; var ttl: CacheTTL; var defers: Bool }
        typealias Model = AnthropicModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        /// A refusal over a thinking block bound to another conversation arrives before any event, so the round is sent again once with the
        /// API's own remedy, and every later round of the turn asks for it up front. A server that refuses `tool_choice` is asked once more without it.
        func respond(to request: LanguageModelExecutorGenerationRequest, model: AnthropicModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            var sendsToolChoice = true
            while true {
                do { return try await send(request, sendsToolChoice: sendsToolChoice, streamingInto: channel) }
                catch let failure as HTTPFailure where sendsToolChoice && failure.isRefusedToolChoice { sendsToolChoice = false }
                catch let failure as HTTPFailure where !configuration.binding.dropsMismatched && failure.isBoundThinking { configuration.binding.dropMismatched() }
            }
        }

        /// The request's token counts, or nil when `usage` carries none. Some providers report them only in `message_delta`, so a later nil never wipes an earlier count.
        private static func input(from usage: [String: Any]?) -> LanguageModelExecutorGenerationChannel.Usage.Input? {
            guard let fresh = usage?["input_tokens"] as? Int else { return nil }
            let cached = usage?["cache_read_input_tokens"] as? Int ?? 0
            return .init(totalTokenCount: fresh + cached + (usage?["cache_creation_input_tokens"] as? Int ?? 0), cachedTokenCount: cached)
        }

        private func send(_ request: LanguageModelExecutorGenerationRequest, sendsToolChoice: Bool, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let key = try configuration.transport.apiKey()
            let drops = configuration.binding.dropsMismatched
            var http = URLRequest(url: configuration.baseURL.appending(components: "v1", "messages"))
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: Self.body(request, model: configuration.modelID, dialect: configuration.dialect, dropMismatched: drops, effort: configuration.effort, sendsToolChoice: sendsToolChoice, ttl: configuration.ttl, defers: configuration.defers,
                                                                         vision: ModelCatalog.traits(configuration.dialect.provider, configuration.modelID).images == true), options: .sortedKeys)
            http.setValue("application/json", forHTTPHeaderField: "content-type")
            configuration.dialect.authenticate(&http, key: key)
            if drops { http.setValue(AnthropicModel.bindingBeta, forHTTPHeaderField: "anthropic-beta") }

            enum Block { case text(String), thinking(String), tool(id: String, name: String, sent: Int), server(start: [String: Any], json: String) }
            var blocks: [Int: Block] = [:], completed = false
            var input = LanguageModelExecutorGenerationChannel.Usage.Input(totalTokenCount: 0, cachedTokenCount: 0), output = 0, reasoning = 0, written = 0
            let callsID = UUID().uuidString
            func usage() -> LanguageModelExecutorGenerationChannel.Response.Action {
                .updateUsage(input: input, output: .init(totalTokenCount: output, reasoningTokenCount: reasoning))
            }
            func keepServerBlock(_ block: [String: Any]) async {
                guard let json = try? JSONSerialization.data(withJSONObject: block, options: .sortedKeys) else { return }
                let id = UUID().uuidString
                await channel.send(.reasoning(entryID: id, action: .appendText("", tokenCount: 0)))
                await channel.send(.reasoning(entryID: id, action: .updateSignature(Data(AnthropicModel.serverMark.utf8) + json, tokenCount: 0)))
            }
            // A request that failed after its first event was billed all the same.
            defer { configuration.clock.clock?.record(TurnUsage(input: max(input.totalTokenCount - input.cachedTokenCount - written, 0), cacheWrite: written, cacheRead: input.cachedTokenCount, output: output)) }
            try await configuration.transport.stream(http, key: key, clock: configuration.clock) { event in
                let index = event["index"] as? Int ?? 0
                switch event["type"] as? String {
                case "message_start":
                    let started = (event["message"] as? [String: Any])?["usage"] as? [String: Any]
                    input = Self.input(from: started) ?? input
                    written = started?["cache_creation_input_tokens"] as? Int ?? written
                    await channel.send(.response(action: usage()))
                case "content_block_start":
                    let block = event["content_block"] as? [String: Any] ?? [:]
                    switch block["type"] as? String {
                    case "text": blocks[index] = .text(UUID().uuidString)
                    case "thinking":
                        let id = UUID().uuidString
                        blocks[index] = .thinking(id)
                        await channel.send(.reasoning(entryID: id, action: .appendText("", tokenCount: 0)))
                    case "redacted_thinking":
                        // Its opaque `data` rides the entry's signature, so the block replays unchanged next to the call it came with.
                        let id = UUID().uuidString
                        await channel.send(.reasoning(entryID: id, action: .appendText("", tokenCount: 0)))
                        await channel.send(.reasoning(entryID: id, action: .updateSignature(Data((AnthropicModel.redactedMark + (block["data"] as? String ?? "")).utf8), tokenCount: 0)))
                    case "tool_use":
                        let id = block["id"] as? String ?? UUID().uuidString, name = block["name"] as? String ?? ""
                        blocks[index] = .tool(id: id, name: name, sent: 0)
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments("", tokenCount: 0))))
                    case "server_tool_use": blocks[index] = .server(start: block, json: "")
                    case "tool_search_tool_result": await keepServerBlock(block)
                    default: break
                    }
                case "content_block_delta":
                    let delta = event["delta"] as? [String: Any] ?? [:]
                    // A text or thinking fragment counting 0 tokens is held back by the session until the round ends, so the same count of 1 goes in every adapter.
                    switch (blocks[index], delta["type"] as? String) {
                    case (.text(let id)?, "text_delta"): await channel.send(.response(entryID: id, action: .appendText(delta["text"] as? String ?? "", tokenCount: 1)))
                    case (.thinking(let id)?, "thinking_delta"): await channel.send(.reasoning(entryID: id, action: .appendText(delta["thinking"] as? String ?? "", tokenCount: 1)))
                    case (.thinking(let id)?, "signature_delta"): await channel.send(.reasoning(entryID: id, action: .updateSignature(Data((delta["signature"] as? String ?? "").utf8), tokenCount: 0)))
                    case (.tool(let id, let name, let sent)?, "input_json_delta"):
                        let piece = delta["partial_json"] as? String ?? ""
                        blocks[index] = .tool(id: id, name: name, sent: sent + piece.utf8.count)
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments(piece, tokenCount: 0))))
                    case (.server(let start, let json)?, "input_json_delta"): blocks[index] = .server(start: start, json: json + (delta["partial_json"] as? String ?? ""))
                    default: break
                    }
                case "content_block_stop":
                    if case .tool(let id, let name, 0)? = blocks[index] { await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: name, action: .appendArguments("{}", tokenCount: 0)))) }
                    if case .server(var block, let json)? = blocks[index] {
                        if let input = try? JSONSerialization.jsonObject(with: Data(json.utf8)) { block["input"] = input }
                        await keepServerBlock(block)
                    }
                case "message_delta":
                    let used = event["usage"] as? [String: Any]
                    output = used?["output_tokens"] as? Int ?? output
                    // Only the last message_delta carries the breakdown.
                    reasoning = (used?["output_tokens_details"] as? [String: Any])?["thinking_tokens"] as? Int ?? reasoning
                    input = Self.input(from: used) ?? input
                    written = used?["cache_creation_input_tokens"] as? Int ?? written
                    await channel.send(.response(action: usage()))
                    if (event["delta"] as? [String: Any])?["stop_reason"] is String { completed = true }
                    if (event["delta"] as? [String: Any])?["stop_reason"] as? String == "max_tokens" {
                        // The cut falls in the last block, so only that one can be a call with half its arguments.
                        let last = blocks.keys.max().flatMap { blocks[$0] }
                        if case .tool? = last { throw Wire.cutOffInToolCall }
                        if case .text(let id)? = last { await Wire.noteCutOff(channel, after: id, hadText: true) } else { await Wire.noteCutOff(channel, after: UUID().uuidString, hadText: false) }
                    }
                    if (event["delta"] as? [String: Any])?["stop_reason"] as? String == "refusal" { throw ChatError.modelDeclined(String(localized: "Claude declined this request. Rephrase it, or switch models.", bundle: .module, comment: "Chat error banner")) }
                case "message_stop": completed = true
                case "error":
                    throw CloudTransport.failure(inStream: event["error"] as? [String: Any] ?? [:], key: key)
                default: break
                }
            }
            // A stream that ends before the model said it was done is a cut connection, not a short answer.
            guard completed else { throw URLError(.networkConnectionLost) }
            RickLog.info("cache on \(configuration.dialect.provider.rawValue, privacy: .public): \(input.cachedTokenCount) read, \(written) written, \(input.totalTokenCount - input.cachedTokenCount - written) uncached, \(output) output\(TurnTag.logSuffix, privacy: .public)")
        }

        /// A request that nothing will follow up on: no tools, one prompt, and no earlier reply or tool round. Caching it would only pay the write.
        static func isOneShot(_ request: LanguageModelExecutorGenerationRequest) -> Bool {
            guard request.enabledToolDefinitions.isEmpty else { return false }
            var prompts = 0
            for entry in request.transcript {
                switch entry {
                case .prompt: prompts += 1
                case .response, .toolCalls, .toolOutput: return false
                default: break
                }
            }
            return prompts <= 1
        }

        /// The Messages request for one model round. Every thinking block of the history is sent back as it came, which the API requires in the turn in progress and keeps or drops by model for earlier ones;
        /// a block that no longer follows what it followed is refused or dropped by the API, which `respond` answers with `ThinkingBinding`.
        /// A failed call's result carries `is_error` for Anthropic; MiniMax documents no such field. A picture in a tool result goes inside the `tool_result` for Anthropic. MiniMax documents images only as message content, so its pictures follow the round's results as image blocks of the same user message.
        /// Without `vision` the pictures are left out and the tool's text stands alone.
        static func body(_ request: LanguageModelExecutorGenerationRequest, model: String, dialect: AnthropicDialect = .anthropic, dropMismatched: Bool = false, effort: Effort = .default, sendsToolChoice: Bool = true, ttl: CacheTTL = .fiveMinutes, defers: Bool = true, vision: Bool = true) throws -> [String: Any] {
            var system: [String] = [], messages: [(role: String, content: [[String: Any]])] = [], pictures: [[String: Any]] = []
            func add(_ role: String, _ blocks: [[String: Any]]) {
                guard !blocks.isEmpty else { return }
                if messages.last?.role == role { messages[messages.count - 1].content += blocks } else { messages.append((role, blocks)) }
            }
            // The app's progress ledger changes every round, so it is held back and sent as the request's last block, after the cache marks.
            let (transcript, ledger) = PlanState.splittingLedger(request.transcript)
            func parts(_ segments: [Transcript.Segment]) -> [[String: Any]] {
                Wire.blocks(segments, limits: .anthropic).map {
                    switch $0 {
                    case .text(let text): ["type": "text", "text": text]
                    case .image(let image): ["type": "image", "source": ["type": "base64", "media_type": image.mediaType, "data": image.base64]]
                    }
                }
            }
            func addPictures() {
                add("user", pictures)
                pictures = []
            }
            var turnStart = -1
            for entry in transcript {
                if case .toolOutput = entry {} else { addPictures() }
                switch entry {
                case .instructions(let item): system.append(Wire.text(item.segments))
                case .prompt(let item):
                    add("user", parts(item.segments))
                    if let last = messages.last, last.role == "user", !last.content.contains(where: { $0["type"] as? String == "tool_result" }) { turnStart = messages.count - 1 }
                case .response(let item): add("assistant", parts(item.segments).filter { $0["type"] as? String == "text" })
                case .reasoning(let item):
                    let signature = item.signature.flatMap { String(data: $0, encoding: .utf8) }
                    if let signature, signature.hasPrefix(AnthropicModel.serverMark) {
                        if let block = (try? JSONSerialization.jsonObject(with: Data(signature.dropFirst(AnthropicModel.serverMark.count).utf8))) as? [String: Any] { add("assistant", [block]) }
                    } else if let signature, signature.hasPrefix(AnthropicModel.redactedMark) {
                        add("assistant", [["type": "redacted_thinking", "data": String(signature.dropFirst(AnthropicModel.redactedMark.count))]])
                    } else if signature != nil || dialect == .minimax {
                        var block: [String: Any] = ["type": "thinking", "thinking": Wire.text(item.segments)]
                        block["signature"] = signature
                        add("assistant", [block])
                    }
                case .toolCalls(let calls): add("assistant", try calls.map { ["type": "tool_use", "id": id($0.id), "name": $0.toolName, "input": try Wire.object($0.arguments)] })
                case .toolOutput(let item):
                    let segments = item.segments
                    let text = Wire.text(segments), seen = vision ? parts(segments).filter { $0["type"] as? String == "image" } : []
                    var content: Any = text.isEmpty ? "(no output)" : text
                    if dialect == .anthropic, !seen.isEmpty { content = (text.isEmpty ? [] : [["type": "text", "text": text]]) + seen }
                    else if dialect == .minimax { pictures += seen }
                    var result: [String: Any] = ["type": "tool_result", "tool_use_id": id(item.id), "content": content]
                    if dialect == .anthropic, item.failed { result["is_error"] = true }
                    add("user", [result])
                case .data: break
                @unknown default: break
                }
            }
            addPictures()
            if messages.first?.role == "assistant" { messages.insert(("user", [["type": "text", "text": "(The conversation so far was shortened.)"]]), at: 0) }
            // Up to four breakpoints: the last tool (tools cache as one prefix), the system prompt, the last message, which each round moves forward so the next reads back what this one wrote,
            // and the message the turn before this one last sent, which lasts as long as the tools do so a pause between messages keeps the history. With no turn before, the message ahead of the last takes that mark.
            // That message is two before `turnStart`, not the reply between them: the reply was never sent, so a 1h mark on it is a miss, and a miss at a 1h mark discards the 5m entries before it, which rewrote the whole
            // last turn every turn. Source: platform.claude.com prompt-caching, mixing TTLs, 2026-11-15.
            // Prompts under the model's minimum are simply not cached. A thinking block, redacted or not, and a server-side block cannot carry one, so a message that is only those gets none.
            let caches = dialect == .minimax || !isOneShot(request)
            let stable = (dialect == .anthropic ? ttl : .fiveMinutes).marker
            func mark(_ message: Int, _ marker: [String: String] = CacheTTL.fiveMinutes.marker) {
                if messages.indices.contains(message), let block = messages[message].content.lastIndex(where: { !["thinking", "redacted_thinking", "server_tool_use", "tool_search_tool_result"].contains($0["type"] as? String ?? "") }) {
                    messages[message].content[block]["cache_control"] = marker
                }
            }
            if caches {
                mark(messages.count - 1)
                if dialect == .anthropic { turnStart > 1 ? mark(turnStart - 2, stable) : mark(messages.count - 2) }
            }
            if let ledger { add("user", [["type": "text", "text": ledger]]) }
            var body: [String: Any] = [
                "model": model, "stream": true,
                "max_tokens": request.generationOptions.maximumResponseTokens ?? ModelRouter.cloudReplyTokens,
                "messages": messages.map { ["role": $0.role, "content": $0.content] },
            ]
            body["thinking"] = dialect.thinking(model: model, dropMismatched: dropMismatched, effort: effort)
            if dialect == .anthropic, let level = effort.anthropicEffort { body["output_config"] = ["effort": level] }
            if dialect == .anthropic, let schema = request.schema {
                var config = body["output_config"] as? [String: Any] ?? [:]
                config["format"] = ["type": "json_schema", "schema": try Wire.replySchema(schema, limited: true)]
                body["output_config"] = config
            }
            if !system.isEmpty {
                var block: [String: Any] = ["type": "text", "text": system.joined(separator: "\n\n")]
                if caches { block["cache_control"] = stable }
                body["system"] = [block]
            }
            if !request.enabledToolDefinitions.isEmpty {
                var tools: [[String: Any]] = try request.enabledToolDefinitions.map { ["name": $0.name, "description": $0.description, "input_schema": try Wire.schema($0)] }
                // Anthropic's search needs one tool that is not deferred. The core tools (`find` among them) stay in the cached prefix and every other tool is declared deferred, after the search tool,
                // so a tool the model discovers changes no byte before the messages. A deferred tool cannot carry `cache_control`, so the mark goes on the last tool that is not deferred.
                func isCore(_ tool: [String: Any]) -> Bool { AnthropicModel.core.contains(tool["name"] as? String ?? "") }
                let direct = tools.filter(isCore), rest = tools.filter { !isCore($0) }
                if dialect == .anthropic, defers, !direct.isEmpty, !rest.isEmpty {
                    tools = direct + [AnthropicModel.nativeSearch] + rest.map { $0.merging(["defer_loading": true]) { $1 } }
                    if caches { tools[direct.count]["cache_control"] = stable }
                } else if caches { tools[tools.count - 1]["cache_control"] = stable }
                body["tools"] = tools
                // The history keeps its tool_use blocks, which the API accepts only beside tool definitions, so a round that may not call tools says so here instead.
                if sendsToolChoice && request.generationOptions.toolCallingMode == .disallowed { body["tool_choice"] = ["type": "none"] }
            }
            return body
        }

        /// Tool ids may hold only letters, digits, `_` and `-`; another model's ids are mapped the same way on the call and on its result.
        private static func id(_ raw: String) -> String { raw.replacing(/[^A-Za-z0-9_\-]/, with: "_") }
    }
}

/// Whether this turn's requests ask the API to drop thinking blocks it can no longer verify, which happens after a mid-turn compaction rewrote earlier history.
final class ThinkingBinding: Hashable, Sendable {
    private let drops = OSAllocatedUnfairLock(initialState: false)
    var dropsMismatched: Bool { drops.withLock { $0 } }
    func dropMismatched() { drops.withLock { $0 = true } }
    static func == (a: ThinkingBinding, b: ThinkingBinding) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

extension HTTPFailure {
    var isBoundThinking: Bool { status == 400 && message.localizedCaseInsensitiveContains("bound to a different conversation") }
    var isRefusedToolChoice: Bool { status == 400 && message.localizedCaseInsensitiveContains("tool_choice") }
}
