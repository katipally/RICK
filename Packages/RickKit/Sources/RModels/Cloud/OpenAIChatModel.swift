import Foundation
import FoundationModels
import RChat
import os

/// How one server's Chat Completions differs from the plainest dialect, as data the request is built from.
struct OpenAIQuirks: Hashable, Sendable {
    /// api.openai.com rejects `max_tokens` on its newer models and takes `max_completion_tokens`; most other servers only know `max_tokens`.
    var usesMaxCompletionTokens = false
    /// Asks for a final usage chunk. A server that refuses `stream_options` is asked again without it.
    var sendsStreamUsage = true
    /// Sends the latest tool-using turn's reasoning back as `reasoning_content`, which DeepSeek requires there and others ignore or reject.
    var echoesReasoning = false
    /// Thinking levels the server refused. Only a refused level is dropped, so picking another one in Settings is tried afresh.
    var refusedEfforts: Set<Effort> = []
    /// OpenRouter takes `reasoning: {effort}` or `{enabled: false}`; every other server takes `reasoning_effort`.
    var effortObject = false
    /// Sends `tool_choice: "none"` on a round that may not call tools. A server that refuses `tool_choice` is asked again without it.
    var sendsToolChoice = true
    /// OpenRouter caches an Anthropic model only when asked, with `cache_control` on content parts: the system prompt for the model's `ttl` (tools come before it in Anthropic's prefix, so it
    /// covers them) and the last two messages for 5 minutes. A top-level `cache_control` would take one of Anthropic's four breakpoints and fix every one at 5 minutes. Sent for Anthropic
    /// models only. A server that refuses it is asked again without it. OpenAI, Gemini 2.5+ and DeepSeek cache by themselves.
    /// Source: openrouter.ai/docs/guides/best-practices/prompt-caching, 2026-11-15.
    var cachesAnthropic = false

    /// The server enforces `response_format` `json_schema`, so a reply shaped by a schema can be asked of it. Only api.openai.com is known to; another server may ignore it or refuse it.
    /// Source: developers.openai.com structured-outputs, 2026-11-22.
    var enforcesSchema = false

    /// The server takes no `tools` parameter, so tools travel as text in the prompt (`PromptTools`). Set from the catalog or the provider's list, or learned from a refusal and kept across launches.
    var promptTools = false

    static let openAI = OpenAIQuirks(usesMaxCompletionTokens: true, enforcesSchema: true)
}

/// What servers refused, per address and model, so the extra 400 is paid once instead of every round. Only the prompt-tools verdict outlives the process (`defaults`),
/// since the others are cheap to learn again and a refusal of `tools` would otherwise cost a failed round on every launch.
// UserDefaults is documented thread-safe but not marked Sendable in this SDK.
final class LearnedQuirks: Hashable, @unchecked Sendable {
    static let shared = LearnedQuirks(defaults: .standard)
    static let promptToolsKey = "rick.promptToolModels"
    private let found = OSAllocatedUnfairLock(initialState: [String: OpenAIQuirks]())
    private let defaults: UserDefaults?
    init(defaults: UserDefaults? = nil) { self.defaults = defaults }
    private static func slot(_ base: URL, _ model: String) -> String { "\(base.absoluteString) \(model)" }
    func quirks(_ base: URL, _ model: String, default quirks: OpenAIQuirks) -> OpenAIQuirks {
        let slot = Self.slot(base, model)
        var known = found.withLock { $0[slot] } ?? quirks
        if defaults?.stringArray(forKey: Self.promptToolsKey)?.contains(slot) == true { known.promptTools = true }
        return known
    }
    func remember(_ quirks: OpenAIQuirks, _ base: URL, _ model: String) {
        let slot = Self.slot(base, model)
        found.withLock { $0[slot] = quirks }
        guard quirks.promptTools, let defaults else { return }
        let slots = defaults.stringArray(forKey: Self.promptToolsKey) ?? []
        if !slots.contains(slot) { defaults.set(slots + [slot], forKey: Self.promptToolsKey) }
    }
    /// Forgets the verdict, for a server that has since gained tool support.
    func forgetPromptTools(_ base: URL, _ model: String) {
        let slot = Self.slot(base, model)
        found.withLock { $0[slot]?.promptTools = false }
        defaults?.set((defaults?.stringArray(forKey: Self.promptToolsKey) ?? []).filter { $0 != slot }, forKey: Self.promptToolsKey)
    }
    static func == (a: LearnedQuirks, b: LearnedQuirks) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// Any server that speaks OpenAI Chat Completions streaming, with the user's own key (empty for a local server). Streams text, reasoning and tool calls into a `LanguageModelSession`.
struct OpenAIChatModel: LanguageModel {
    var transport: CloudTransport
    var modelID: String
    /// The API root, such as `https://api.openai.com/v1`; requests go to `chat/completions` under it.
    var baseURL: URL
    var quirks = OpenAIQuirks()
    var learned = LearnedQuirks()
    var effort = Effort.default
    /// How long the system prompt is kept when `quirks.cachesAnthropic` asks for caching.
    var ttl = CacheTTL.fiveMinutes
    /// False for a model known to read text only, so a turn with images is routed elsewhere instead of failing here.
    var vision = true
    /// Tool calling holds on either transport: native `tools`, or text in the prompt when `quirks.promptTools` says the server has none.
    var capabilities: LanguageModelCapabilities {
        var set: [LanguageModelCapabilities.Capability] = [.toolCalling, .reasoning]
        if vision { set.append(.vision) }
        if quirks.enforcesSchema { set.append(.guidedGeneration) }
        return LanguageModelCapabilities(set)
    }
    var executorConfiguration: Executor.Configuration { .init(transport: transport, modelID: modelID, baseURL: baseURL, quirks: quirks, learned: learned, clock: TurnClockRef(), effort: effort, ttl: ttl) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var transport: CloudTransport; var modelID: String; var baseURL: URL; var quirks: OpenAIQuirks; var learned: LearnedQuirks; var clock: TurnClockRef; var effort: Effort; var ttl: CacheTTL }
        typealias Model = OpenAIChatModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        /// A 400 that names `stream_options`, `reasoning_content`, `tool_choice`, `cache_control`, the `tools` parameter or the thinking level is answered once by changing exactly that and asking again. Each fix only
        /// ever grows what is remembered, so there are at most six more rounds, and a 400 arrives before any of the reply.
        func respond(to request: LanguageModelExecutorGenerationRequest, model: OpenAIChatModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let vision = model.vision
            let learned = configuration.learned, base = configuration.baseURL, id = configuration.modelID
            var quirks = learned.quirks(base, id, default: configuration.quirks)
            while true {
                do { return try await send(request, quirks: quirks, vision: vision, streamingInto: channel) }
                catch let failure as HTTPFailure where failure.status == 400 || failure.isRefusedTools {
                    if quirks.sendsStreamUsage && failure.message.localizedCaseInsensitiveContains("stream_options") { quirks.sendsStreamUsage = false }
                    else if !quirks.echoesReasoning && failure.message.localizedCaseInsensitiveContains("reasoning_content") { quirks.echoesReasoning = true }
                    else if quirks.sendsToolChoice && failure.message.localizedCaseInsensitiveContains("tool_choice") { quirks.sendsToolChoice = false }
                    else if quirks.cachesAnthropic && failure.message.localizedCaseInsensitiveContains("cache_control") { quirks.cachesAnthropic = false }
                    else if configuration.effort != .default && !quirks.refusedEfforts.contains(configuration.effort) && refusesEffort(failure.message) { quirks.refusedEfforts.insert(configuration.effort) }
                    else if !quirks.promptTools && !request.enabledToolDefinitions.isEmpty && failure.isRefusedTools { quirks.promptTools = true }
                    else { throw failure }
                    learned.remember(quirks, base, id)
                }
            }
        }

        /// Whether a 400 is about the thinking level sent: it names reasoning or effort, or calls the very value sent unsupported.
        private func refusesEffort(_ message: String) -> Bool {
            let text = message.lowercased()
            if text.contains("effort") || text.contains("reasoning") && !text.contains("reasoning_content") { return true }
            let sent = configuration.effort.chatValue(model: configuration.modelID) ?? configuration.effort.rawValue
            return (text.contains("unsupported value") || text.contains("invalid value")) && ["'", "\""].contains { text.contains("\($0)\(sent)\($0)") }
        }

        private func send(_ request: LanguageModelExecutorGenerationRequest, quirks: OpenAIQuirks, vision: Bool, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let key = try configuration.transport.apiKey()
            var http = URLRequest(url: configuration.baseURL.appending(components: "chat", "completions"))
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: Self.body(request, model: configuration.modelID, quirks: quirks, effort: configuration.effort, vision: vision, ttl: configuration.ttl), options: .sortedKeys)
            http.setValue("application/json", forHTTPHeaderField: "content-type")
            if !key.isEmpty { http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }

            struct Call { var id: String; var name: String; var sent = 0 }
            var calls: [Call] = [], slots: [Int: Int] = [:], wrote = false, completed = false, spent: TurnUsage?
            var prompted = PromptTools.Parser(known: Set(request.enabledToolDefinitions.map(\.name)))
            defer { if let spent { configuration.clock.clock?.record(spent) } }
            let textID = UUID().uuidString, reasoningID = UUID().uuidString, callsID = UUID().uuidString
            func show(_ pieces: [PromptTools.Piece]) async {
                for piece in pieces {
                    switch piece {
                    case .text(let text): wrote = true; await channel.send(.response(entryID: textID, action: .appendText(text, tokenCount: 1)))
                    case .call(let call):
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: UUID().uuidString, name: call.name, action: .appendArguments(call.arguments, tokenCount: 0))))
                    }
                }
            }
            try await configuration.transport.stream(http, key: key, clock: configuration.clock) { event in
                if let error = event["error"] { throw Self.failure(inStream: error, key: key) }
                if event["done"] as? Bool == true { completed = true; return }
                if let used = event["usage"] as? [String: Any] {
                    let cached = (used["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
                    let thought = (used["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int ?? 0
                    spent = TurnUsage(input: max((used["prompt_tokens"] as? Int ?? 0) - cached, 0), cacheRead: cached, output: used["completion_tokens"] as? Int ?? 0)
                    await channel.send(.response(action: .updateUsage(
                        input: .init(totalTokenCount: used["prompt_tokens"] as? Int ?? 0, cachedTokenCount: cached),
                        output: .init(totalTokenCount: used["completion_tokens"] as? Int ?? 0, reasoningTokenCount: thought))))
                }
                guard let choice = (event["choices"] as? [[String: Any]])?.first else { return }
                let delta = choice["delta"] as? [String: Any] ?? [:]
                if let refusal = delta["refusal"] as? String, !refusal.isEmpty { throw ChatError.modelDeclined(refusal) }
                if let thought = delta["reasoning_content"] as? String ?? delta["reasoning"] as? String, !thought.isEmpty {
                    await channel.send(.reasoning(entryID: reasoningID, action: .appendText(thought, tokenCount: 1)))
                }
                if let text = delta["content"] as? String, !text.isEmpty {
                    if quirks.promptTools { await show(prompted.push(text)) }
                    else {
                        wrote = true
                        await channel.send(.response(entryID: textID, action: .appendText(text, tokenCount: 1)))
                    }
                }
                for entry in delta["tool_calls"] as? [[String: Any]] ?? [] {
                    let function = entry["function"] as? [String: Any] ?? [:]
                    let index = entry["index"] as? Int, id = (entry["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    // Some servers reuse one index for every call and tell them apart by id alone; others send no index at all.
                    let name = function["name"] as? String ?? ""
                    // A fragment with neither index nor id continues the last call, unless it opens one by naming a function.
                    var slot = index.flatMap { slots[$0] } ?? (index == nil && id == nil ? (name.isEmpty ? calls.indices.last : nil) : id.flatMap { id in calls.firstIndex { $0.id == id } })
                    if let known = slot, let id, calls[known].id != id { slot = nil }
                    if slot == nil {
                        calls.append(Call(id: id ?? UUID().uuidString, name: name))
                        slot = calls.count - 1
                        if let index { slots[index] = slot }
                    }
                    let call = slot!
                    let piece = function["arguments"] as? String ?? ""
                    calls[call].sent += piece.utf8.count
                    await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: calls[call].id, name: calls[call].name, action: .appendArguments(piece, tokenCount: 0))))
                }
                guard let reason = (choice["finish_reason"] as? String)?.lowercased(), !reason.isEmpty else { return }
                completed = true
                if reason == "content_filter" { throw ChatError.modelDeclined(String(localized: "The provider's content filter stopped this reply. Rephrase the request, or switch models.", bundle: .module, comment: "Chat error banner")) }
                if reason == "length" {
                    if !calls.isEmpty || prompted.isOpen { throw Wire.cutOffInToolCall }
                    await show(prompted.finish())
                    await Wire.noteCutOff(channel, after: textID, hadText: wrote)
                }
                for call in calls.indices where calls[call].sent == 0 {
                    calls[call].sent = 2
                    await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: calls[call].id, name: calls[call].name, action: .appendArguments("{}", tokenCount: 0))))
                }
            }
            // A stream that ends before the model said it was done is a cut connection, not a short answer.
            await show(prompted.finish())
            guard completed else { throw URLError(.networkConnectionLost) }
        }

        /// An error object inside a 200 stream, as the status it would have had outside one. Servers name the cause in `code` or `type`, or send a number.
        private static func failure(inStream error: Any, key: String) -> HTTPFailure {
            let fields = error as? [String: Any] ?? ["message": error]
            let status = switch fields["code"] as? String ?? fields["type"] as? String {
            case "invalid_api_key", "authentication_error": 401
            case "rate_limit_exceeded", "rate_limit_error", "insufficient_quota": 429
            case "context_length_exceeded", "invalid_request_error": 400
            default: fields["code"] as? Int ?? fields["status"] as? Int ?? 500
            }
            return HTTPFailure(status: status, message: CloudTransport.scrub(fields["message"] as? String ?? "", key: key))
        }

        /// The Chat Completions request for one model round. Reasoning is replayed only when `quirks.echoesReasoning` asks, and then only for the
        /// latest tool-using turn. A `tool` message holds text only, so a picture in a tool result follows the round's results as a user message, and is left out without `vision`.
        static func body(_ request: LanguageModelExecutorGenerationRequest, model: String, quirks: OpenAIQuirks, effort: Effort = .default, vision: Bool = true, ttl: CacheTTL = .fiveMinutes) throws -> [String: Any] {
            var system: [String] = [], messages: [[String: Any]] = [], pictures: [[String: Any]] = []
            var resultsOpen = false
            var assistant = (text: "", reasoning: "", calls: [[String: Any]]())
            func flush() {
                defer { assistant = ("", "", []) }
                guard !assistant.text.isEmpty || !assistant.calls.isEmpty else { return }
                var message: [String: Any] = ["role": "assistant", "content": assistant.text.isEmpty ? NSNull() : assistant.text]
                if !assistant.calls.isEmpty { message["tool_calls"] = assistant.calls }
                if !assistant.reasoning.isEmpty { message["reasoning_content"] = assistant.reasoning }
                messages.append(message)
            }
            // The app's progress ledger changes every round, so it is held back and sent as the request's last message, after the cache marks.
            let (transcript, ledger) = PlanState.splittingLedger(request.transcript)
            func content(_ segments: [Transcript.Segment]) -> Any? {
                let blocks = Wire.blocks(segments, limits: .openAI)
                if case .text(let text)? = blocks.first, blocks.count == 1 { return text }
                if blocks.isEmpty { return nil }
                return blocks.map {
                    switch $0 {
                    case .text(let text): ["type": "text", "text": text] as [String: Any]
                    case .image(let image): ["type": "image_url", "image_url": ["url": "data:\(image.mediaType);base64,\(image.base64)"]]
                    }
                }
            }
            func addPictures() {
                if !pictures.isEmpty { messages.append(["role": "user", "content": [["type": "text", "text": "Picture from the tool result above."]] + pictures]) }
                pictures = []
            }
            let lastPrompt = transcript.lastIndex { if case .prompt = $0 { true } else { false } } ?? -1
            for (position, entry) in transcript.enumerated() {
                if case .toolOutput = entry {} else { addPictures(); resultsOpen = false }
                switch entry {
                case .response, .reasoning, .toolCalls, .data: break
                default: flush()
                }
                switch entry {
                case .instructions(let item): system.append(Wire.text(item.segments))
                case .prompt(let item): if let parts = content(item.segments) { messages.append(["role": "user", "content": parts]) }
                case .response(let item): assistant.text += (assistant.text.isEmpty ? "" : "\n") + Wire.text(item.segments)
                case .reasoning(let item): if quirks.echoesReasoning && position > lastPrompt { assistant.reasoning += Wire.text(item.segments) }
                case .toolCalls(let calls) where quirks.promptTools:
                    assistant.text += (assistant.text.isEmpty ? "" : "\n") + calls.map { PromptTools.callText(name: $0.toolName, arguments: Wire.arguments($0.arguments)) }.joined(separator: "\n")
                case .toolCalls(let calls):
                    assistant.calls += calls.map { ["id": id($0.id), "type": "function", "function": ["name": $0.toolName, "arguments": Wire.arguments($0.arguments)]] }
                case .toolOutput(let item) where quirks.promptTools:
                    let text = Wire.text(item.segments)
                    let result = PromptTools.resultText(name: item.toolName, text.isEmpty ? "(no output)" : text)
                    // Results of one round share a user message, so roles keep alternating for servers whose chat template demands it.
                    if resultsOpen, let last = messages.indices.last, let before = messages[last]["content"] as? String { messages[last]["content"] = before + "\n" + result }
                    else { messages.append(["role": "user", "content": result]); resultsOpen = true }
                    if vision, let blocks = content(item.segments.filter { if case .attachment = $0 { true } else { false } }) as? [[String: Any]] { pictures += blocks }
                case .toolOutput(let item):
                    let segments = item.segments
                    let text = Wire.text(segments)
                    messages.append(["role": "tool", "tool_call_id": id(item.id), "content": text.isEmpty ? "(no output)" : text])
                    if vision, let blocks = content(item.segments.filter { if case .attachment = $0 { true } else { false } }) as? [[String: Any]] { pictures += blocks }
                case .data: break
                @unknown default: break
                }
            }
            flush()
            addPictures()
            if messages.first?["role"] as? String != "user" { messages.insert(["role": "user", "content": "(The conversation so far was shortened.)"], at: 0) }
            let caches = quirks.cachesAnthropic && ["anthropic/", "~anthropic/"].contains(where: model.hasPrefix) && !AnthropicModel.Executor.isOneShot(request)
            if caches {
                var left = 2
                for index in messages.indices.reversed() where mark(&messages[index], .fiveMinutes) {
                    left -= 1
                    if left == 0 { break }
                }
            }
            if quirks.promptTools, !request.enabledToolDefinitions.isEmpty, request.generationOptions.toolCallingMode != .disallowed {
                system.append(try PromptTools.instructions(request.enabledToolDefinitions))
            }
            if !system.isEmpty {
                var message: [String: Any] = ["role": "system", "content": system.joined(separator: "\n\n")]
                if caches { _ = mark(&message, ttl) }
                messages.insert(message, at: 0)
            }
            if let ledger { messages.append(["role": "user", "content": ledger]) }
            var body: [String: Any] = ["model": model, "stream": true, "messages": messages]
            body[quirks.usesMaxCompletionTokens ? "max_completion_tokens" : "max_tokens"] = request.generationOptions.maximumResponseTokens ?? ModelRouter.cloudReplyTokens
            if quirks.sendsStreamUsage { body["stream_options"] = ["include_usage": true] }
            if quirks.usesMaxCompletionTokens, !system.isEmpty { body["prompt_cache_key"] = Wire.cacheKey(system) }
            if effort != .default, !quirks.refusedEfforts.contains(effort) {
                if quirks.effortObject { body["reasoning"] = effort == .off ? ["enabled": false] : ["effort": effort.rawValue] }
                else { body["reasoning_effort"] = effort.chatValue(model: model) }
            }
            if quirks.enforcesSchema, let schema = request.schema {
                body["response_format"] = ["type": "json_schema", "json_schema": ["name": "reply", "strict": true, "schema": try strictReply(schema)]]
            }
            if !request.enabledToolDefinitions.isEmpty, !quirks.promptTools {
                if quirks.usesMaxCompletionTokens, let forced = ModelCatalog.traits(.openai, model).toolsEffort { body["reasoning_effort"] = forced }
                body["tools"] = try request.enabledToolDefinitions.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": try Wire.schema($0)]] }
                if quirks.sendsToolChoice && request.generationOptions.toolCallingMode == .disallowed { body["tool_choice"] = "none" }
            }
            return body
        }

        /// The reply schema in OpenAI's strict form: no bounds, and every property required; one that was optional also accepts null, so the model is not made to invent a value.
        static func strictReply(_ schema: GenerationSchema) throws -> Any {
            func requiring(_ node: Any) -> Any {
                switch node {
                case var object as [String: Any]:
                    object = object.mapValues(requiring)
                    if let properties = object["properties"] as? [String: Any] {
                        let mandatory = Set(object["required"] as? [String] ?? [])
                        object["properties"] = properties.reduce(into: [String: Any]()) { $0[$1.key] = mandatory.contains($1.key) ? $1.value : ["anyOf": [$1.value, ["type": "null"]]] }
                        object["required"] = properties.keys.sorted()
                    }
                    return object
                case let list as [Any]: return list.map(requiring)
                default: return node
                }
            }
            return requiring(try Wire.replySchema(schema, limited: true))
        }

        /// Puts a breakpoint on the message's last text part, turning plain text into one part for it. False for a message with no text, such as an assistant turn that only calls tools.
        private static func mark(_ message: inout [String: Any], _ ttl: CacheTTL) -> Bool {
            if let text = message["content"] as? String, !text.isEmpty {
                message["content"] = [["type": "text", "text": text, "cache_control": ttl.marker]]
                return true
            }
            guard var parts = message["content"] as? [[String: Any]], let last = parts.lastIndex(where: { $0["type"] as? String == "text" }) else { return false }
            parts[last]["cache_control"] = ttl.marker
            message["content"] = parts
            return true
        }

        /// Tool ids may hold only letters, digits, `_` and `-`; another model's ids are mapped the same way on the call and on its result.
        private static func id(_ raw: String) -> String { raw.replacing(/[^A-Za-z0-9_\-]/, with: "_") }
    }
}
