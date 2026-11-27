import Foundation
import RChat
import RTools

/// `web search` through the selected model's own provider: one request of its own, on the same key and model, that offers only the provider's search tool and reads back
/// the links the provider cited. The chat request never carries the tool, so its tools, cache prefix and replay stay as they are, and results reach the turn as an ordinary `web` result.
/// Sources, read 2026-11-26: platform.claude.com web-search-tool, developers.openai.com tools-web-search and pricing, openrouter.ai web-search guide, platform.minimax.io server-tools.
struct ProviderSearch: SearchBackend {
    enum Wire: Equatable, Sendable {
        /// Messages API with `web_search_20250305`, the version every listed Claude model takes; the later ones add filtering through code execution, which one search does not need.
        /// MiniMax's copy takes the same tool (in beta) and puts a snippet in each result's `content`.
        case anthropic(AnthropicDialect)
        /// Responses API with `web_search` and `tool_choice: required`, whichever wire the chat itself uses.
        case openAIResponses
        /// Chat Completions with the `web` plugin forced to its Exa engine for every model, since left unset it uses the model provider's own search, which for Gemini is Google's.
        case openRouter
    }

    static let maxTokens = 2_048
    let wire: Wire
    let name: String
    let modelID: String
    let baseURL: URL
    let transport: CloudTransport
    let effort: Effort
    /// The router's network state, so a search agrees with the chat about being offline.
    let online: @Sendable () -> Bool

    func results(for query: String, count: Int) async throws -> [SearchResult] {
        let local = baseURL.host().map(CloudProvider.isOnNetwork) == true
        guard local || online() else { throw SearchFailure.offline }
        let key = try transport.apiKey()
        let url = switch wire {
        case .anthropic: baseURL.appending(components: "v1", "messages")
        case .openAIResponses: baseURL.appending(components: "responses")
        case .openRouter: baseURL.appending(components: "chat", "completions")
        }
        var http = URLRequest(url: url, timeoutInterval: 90)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        if case .anthropic(let dialect) = wire { dialect.authenticate(&http, key: key) } else { http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        http.httpBody = try JSONSerialization.data(withJSONObject: body(query, count: count), options: .sortedKeys)
        let answer: (Data, URLResponse)
        do { answer = try await transport.session.data(for: http) }
        catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: throw SearchFailure.offline
            default: throw SearchFailure.failed(service: name, reason: error.localizedDescription)
            }
        }
        let (data, response) = answer
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        guard (200..<300).contains(status) else {
            let said = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? [String: Any]
            throw SearchFailure.status(status, service: name, retryAfter: HTTPFailure.retryAfter(in: response as? HTTPURLResponse), message: CloudTransport.scrub(said?["message"] as? String ?? "", key: key))
        }
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw SearchFailure.failed(service: name, reason: "its answer could not be read.") }
        TurnClock.current?.bill(Self.usage(reply))
        return try parse(reply)
    }

    /// The search is the point of the request, so the reply is asked to be short: one cited sentence per source, which is where snippets come from.
    private func prompt(_ query: String, count: Int) -> String {
        "Search the web once for exactly this query, in its own language: \(query)\nThen list up to \(count) of the sources you found, one short sentence each, quoting the page and citing it. Add nothing else."
    }

    func body(_ query: String, count: Int) -> [String: Any] {
        switch wire {
        case .anthropic(let dialect):
            // MiniMax documents neither `max_uses` nor `output_config`.
            let tool: [String: Any] = dialect == .anthropic ? ["type": "web_search_20250305", "name": "web_search", "max_uses": 1] : ["type": "web_search_20250305", "name": "web_search"]
            var body: [String: Any] = ["model": modelID, "max_tokens": Self.maxTokens, "messages": [["role": "user", "content": prompt(query, count: count)]], "tools": [tool]]
            // A model with no thinking levels (Claude 4.5 and older) is sent no thinking field at all.
            if effort != .default { body["thinking"] = dialect.thinking(model: modelID, dropMismatched: false, effort: effort) }
            if dialect == .anthropic, let level = effort.anthropicEffort { body["output_config"] = ["effort": level] }
            return body
        case .openAIResponses:
            var body: [String: Any] = ["model": modelID, "store": false, "input": prompt(query, count: count), "max_output_tokens": Self.maxTokens,
                                       "tools": [["type": "web_search"]], "tool_choice": "required", "include": ["web_search_call.action.sources"]]
            // GPT-5 models search only above `minimal`, so the quickest level that still searches is `low`.
            if Effort.levels(provider: CloudProvider.openai.rawValue, modelID: modelID).contains(.low) { body["reasoning"] = ["effort": "low"] }
            return body
        case .openRouter:
            return ["model": modelID, "max_tokens": Self.maxTokens, "messages": [["role": "user", "content": prompt(query, count: count)]],
                    "plugins": [["id": "web", "engine": "exa", "max_results": min(count, 10)]]]
        }
    }

    func parse(_ reply: [String: Any]) throws -> [SearchResult] {
        switch wire {
        case .anthropic: return try Self.anthropic(reply, service: name)
        case .openAIResponses: return Self.responses(reply)
        case .openRouter: return Self.openRouter(reply)
        }
    }

    /// Every `web_search_result` in order, each with the first sentence the reply cited from it, else the result's own `content` (MiniMax). An error block says why the search did not run.
    static func anthropic(_ reply: [String: Any], service: String) throws -> [SearchResult] {
        let content = reply["content"] as? [[String: Any]] ?? []
        var cited: [String: String] = [:]
        for block in content where block["type"] as? String == "text" {
            for citation in block["citations"] as? [[String: Any]] ?? [] {
                if let url = citation["url"] as? String, cited[url] == nil { cited[url] = citation["cited_text"] as? String }
            }
        }
        var results: [SearchResult] = [], searched = false
        for block in content where block["type"] as? String == "web_search_tool_result" {
            searched = true
            if let error = block["content"] as? [String: Any] {
                let code = error["error_code"] as? String ?? "unavailable"
                if code == "too_many_requests" { throw SearchFailure.limited(service, retryAfter: nil) }
                throw SearchFailure.failed(service: service, reason: code == "query_too_long" ? "the query is too long. Use fewer words." : "the search did not run (\(code)).")
            }
            for hit in block["content"] as? [[String: Any]] ?? [] {
                guard let url = hit["url"] as? String else { continue }
                results.append(SearchResult(title: hit["title"] as? String ?? "", url: url, snippet: cited[url] ?? hit["content"] as? String ?? ""))
            }
        }
        guard searched else { throw SearchFailure.failed(service: service, reason: "the model answered without searching. Try again with more specific words.") }
        return results
    }

    /// Cited links first, each with the sentence that cites it, then the other sources the search read. Offsets count Unicode scalars, which is how the reply reads in its own SDKs; the guide does not say.
    static func responses(_ reply: [String: Any]) -> [SearchResult] {
        let output = reply["output"] as? [[String: Any]] ?? []
        var results: [SearchResult] = []
        for item in output where item["type"] as? String == "message" {
            for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" {
                let scalars = Array((part["text"] as? String ?? "").unicodeScalars)
                for note in part["annotations"] as? [[String: Any]] ?? [] where note["type"] as? String == "url_citation" {
                    guard let url = note["url"] as? String else { continue }
                    let start = min(max(note["start_index"] as? Int ?? 0, 0), scalars.count), end = min(max(note["end_index"] as? Int ?? 0, start), scalars.count)
                    results.append(SearchResult(title: note["title"] as? String ?? "", url: url, snippet: String(String.UnicodeScalarView(scalars[start..<end]))))
                }
            }
        }
        for item in output where item["type"] as? String == "web_search_call" {
            for source in (item["action"] as? [String: Any])?["sources"] as? [[String: Any]] ?? [] {
                if let url = source["url"] as? String { results.append(SearchResult(title: "", url: url, snippet: "")) }
            }
        }
        return results
    }

    /// OpenRouter's `url_citation` annotations, which carry the page's own text in `content` when the engine has it.
    static func openRouter(_ reply: [String: Any]) -> [SearchResult] {
        let message = ((reply["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
        return (message["annotations"] as? [[String: Any]] ?? []).compactMap { note in
            guard note["type"] as? String == "url_citation", let citation = note["url_citation"] as? [String: Any], let url = citation["url"] as? String else { return nil }
            return SearchResult(title: citation["title"] as? String ?? "", url: url, snippet: citation["content"] as? String ?? "")
        }
    }

    /// Tokens the search request used, under whichever names the wire reports them, so the turn's usage includes them.
    static func usage(_ reply: [String: Any]) -> TurnUsage {
        let used = reply["usage"] as? [String: Any] ?? [:]
        return TurnUsage(input: used["input_tokens"] as? Int ?? used["prompt_tokens"] as? Int ?? 0, cacheRead: used["cache_read_input_tokens"] as? Int ?? 0,
                         output: used["output_tokens"] as? Int ?? used["completion_tokens"] as? Int ?? 0)
    }
}

extension ModelRouter {
    /// Whether this Mac has a network path now, for a search that goes to a key's service.
    public static var isOnline: Bool { Reachability.shared.isOnline }

    /// Where `web search` goes for the selected model, in a fixed order: its provider's own search, else `key`, else nowhere, with why. Nothing else is tried.
    public func searchPath(key: (any SearchBackend)?) -> SearchPath {
        switch providerSearch() {
        case .success(let search): .provider(search)
        case .failure(let gap): key.map { SearchPath.key($0, gap: gap.reason) } ?? .unavailable(reason: gap.reason)
        }
    }

    struct SearchGap: Error { let reason: String }

    func providerSearch() -> Result<ProviderSearch, SearchGap> {
        guard case .cloud(let provider, let id)? = selection else {
            return .failure(SearchGap(reason: selection == nil ? String(localized: "No model is selected.", bundle: .module, comment: "Why web search is off")
                                                                : String(localized: "Apple's models have no web search.", bundle: .module, comment: "Why web search is off")))
        }
        let wire: ProviderSearch.Wire
        switch provider {
        case .anthropic: wire = .anthropic(.anthropic)
        case .minimax: wire = .anthropic(.minimax)
        case .openai: wire = .openAIResponses
        case .openrouter: wire = .openRouter
        // Google's terms for Grounding with Google Search require its Search Suggestions beside every grounded answer and forbid using the results apart from them,
        // which a tool result handed back to the model cannot honor. Source: aistudio.google.com/docs/terms, read 2026-11-26.
        case .google: return .failure(SearchGap(reason: String(localized: "Gemini's search terms require Google's own search suggestions beside each answer, which Rick cannot show.", bundle: .module, comment: "Why web search is off")))
        case .custom: return .failure(SearchGap(reason: String(localized: "A server you run has no web search Rick can use.", bundle: .module, comment: "Why web search is off")))
        }
        guard ModelCatalog.traits(provider, id).webSearch else { return .failure(SearchGap(reason: String(localized: "\(id) has no web search of its own.", bundle: .module, comment: "Why web search is off; the argument is a model id"))) }
        guard let base = baseURL(provider) else { return .failure(SearchGap(reason: CloudBlock.noAddress(provider).localizedDescription)) }
        let quickest = Effort.quickest(of: Effort.levels(provider: provider.rawValue, modelID: id))
        return .success(ProviderSearch(wire: wire, name: String(localized: "\(provider.company) web search", bundle: .module, comment: "Names where search results came from"), modelID: id, baseURL: base, transport: transport(provider), effort: quickest, online: online))
    }
}
