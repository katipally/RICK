import Foundation
import RHome
import Testing
@testable import RChat
@testable import RModels
@testable import RTools

/// The example response of platform.claude.com/docs/en/agents-and-tools/tool-use/web-search-tool, read 2026-11-26.
nonisolated(unsafe) private let claudeReply: [String: Any] = [
    "role": "assistant", "id": "msg_a930390d3a", "stop_reason": "end_turn",
    "content": [
        ["type": "text", "text": "I'll search for when Claude Shannon was born."],
        ["type": "server_tool_use", "id": "srvtoolu_01WYG3ziw53XMcoyKL4XcZmE", "name": "web_search", "input": ["query": "claude shannon birth date"]],
        ["type": "web_search_tool_result", "tool_use_id": "srvtoolu_01WYG3ziw53XMcoyKL4XcZmE", "content": [
            ["type": "web_search_result", "url": "https://en.wikipedia.org/wiki/Claude_Shannon", "title": "Claude Shannon - Wikipedia",
             "encrypted_content": "EqgfCioIARgBIiQ3YTAwMjY1Mi1mZjM5LTQ1NGUtODgxNC1kNjNjNTk1ZWI3Y...", "page_age": "April 30, 2025"]]],
        ["text": "Based on the search results, ", "type": "text"],
        ["text": "Claude Shannon was born on April 30, 1916, in Petoskey, Michigan", "type": "text", "citations": [
            ["type": "web_search_result_location", "url": "https://en.wikipedia.org/wiki/Claude_Shannon", "title": "Claude Shannon - Wikipedia", "encrypted_index": "Eo8BCioIAhgBIiQyYjQ0OWJmZi1lNm..",
             "cited_text": "Claude Elwood Shannon (April 30, 1916 – February 24, 2001) was an American mathematician, electrical engineer, computer scientist, cryptographer and i..."]]]
    ],
    "usage": ["input_tokens": 6039, "output_tokens": 931, "server_tool_use": ["web_search_requests": 1]]
]

/// The fields of developers.openai.com/api/docs/guides/tools-web-search's example output, read 2026-11-26, with `sources` included.
nonisolated(unsafe) private let responsesReply: [String: Any] = [
    "output": [
        ["type": "web_search_call", "id": "ws_1", "status": "completed",
         "action": ["type": "search", "query": "positive news today", "sources": [["type": "url", "url": "https://news.example.com/a"], ["type": "url", "url": "https://other.example.org/b"]]]],
        ["id": "msg_1", "type": "message", "status": "completed", "role": "assistant", "content": [
            ["type": "output_text", "text": "A café opened. Bees are back.", "annotations": [
                ["type": "url_citation", "start_index": 0, "end_index": 14, "url": "https://news.example.com/a", "title": "Café opens"],
                ["type": "url_citation", "start_index": 15, "end_index": 29, "url": "https://bees.example.net/", "title": "Bees"]]]]]
    ],
    "usage": ["input_tokens": 300, "output_tokens": 40]
]

/// The `url_citation` annotation of openrouter.ai/docs/guides/features/web-search, read 2026-11-26.
nonisolated(unsafe) private let openRouterReply: [String: Any] = [
    "choices": [["message": ["role": "assistant", "content": "Results [example.com](https://example.com/x)", "annotations": [
        ["type": "url_citation", "url_citation": ["url": "https://example.com/x", "title": "Example", "content": "The page's own words.", "start_index": 8, "end_index": 44]]]]]],
    "usage": ["prompt_tokens": 120, "completion_tokens": 30]
]

private func router(_ selection: SelectedModel?, keychain: Keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)"), session: URLSession = .shared) -> ModelRouter {
    var router = ModelRouter(selection: selection, consent: ConsentLedger(Set(CloudProvider.allCases)), baseURLs: ["custom": "http://localhost:11434/v1"], keychain: keychain, session: session, hasKey: { _ in true })
    router.online = { true }
    return router
}

private struct KeyStub: SearchBackend {
    let name = "Tavily"
    func results(for query: String, count: Int) async throws -> [SearchResult] { [] }
}

struct ProviderSearchTests {
    @Test func theProvidersOwnSearchComesFirstThenTheKeyThenATypedRefusal() {
        let searching: [(CloudProvider, String)] = [(.anthropic, "claude-opus-5-5"), (.openai, "gpt-5.6-sol"), (.openrouter, "openai/gpt-6.1-sol"), (.minimax, "MiniMax-M3.1-Flash")]
        for (provider, id) in searching {
            guard case .provider(let backend) = router(.cloud(provider, id: id)).searchPath(key: KeyStub()) else { Issue.record("\(provider) should search itself"); continue }
            #expect(backend.name == "\(provider.company) web search")
        }
        for selection: SelectedModel in [.cloud(.google, id: "gemini-3.8-flash"), .cloud(.custom, id: "llama"), .apple, .pcc] {
            guard case .key(let backend, let gap) = router(selection).searchPath(key: KeyStub()) else { Issue.record("\(selection) should use the key"); continue }
            #expect(backend.name == "Tavily" && !gap.isEmpty)
            guard case .unavailable(let reason) = router(selection).searchPath(key: nil) else { Issue.record("\(selection) should be off"); continue }
            #expect(reason == gap)
        }
        for id in ["claude-opus-4-1", "claude-sonnet-4-20250514", "claude-3-7-sonnet-latest", "claude-opus-4", "us.anthropic.claude-3-5-sonnet-20241022-v2:0"] {
            guard case .key(let backend, let gap) = router(.cloud(.anthropic, id: id)).searchPath(key: KeyStub()) else { Issue.record("\(id) has no search of its own, so the key answers"); continue }
            #expect(backend.name == "Tavily" && gap == "\(id) has no web search of its own.")
            guard case .unavailable(let off) = router(.cloud(.anthropic, id: id)).searchPath(key: nil) else { Issue.record("\(id) with no key: off, not failed"); continue }
            #expect(off == gap)
        }
        for id in ["claude-haiku-4-5-20251001", "claude-sonnet-4-5", "claude-opus-4-8", "claude-mythos-5-2"] {
            guard case .provider = router(.cloud(.anthropic, id: id)).searchPath(key: KeyStub()) else { Issue.record("\(id) searches itself"); continue }
        }
        guard case .unavailable(let reason) = router(nil).searchPath(key: nil) else { Issue.record("no model, no key: off"); return }
        #expect(reason == "No model is selected.")
        guard case .unavailable(let google) = router(.cloud(.google, id: "gemini-4-argon")).searchPath(key: nil) else { return }
        #expect(google.contains("search suggestions"), "Gemini is refused for its terms, not silently")
    }

    @Test func claudesRequestOffersOnlyOneBasicSearchAndTheQuickestThinking() throws {
        let opus = try router(.cloud(.anthropic, id: "claude-opus-5-5")).providerSearch().get().body("東京 天気", count: 20)
        #expect((opus["tools"] as? [[String: Any]])?.first?["type"] as? String == "web_search_20250305" && (opus["tools"] as? [[String: Any]])?.first?["max_uses"] as? Int == 1)
        #expect((opus["output_config"] as? [String: Any])?["effort"] as? String == "low" && (opus["thinking"] as? [String: Any])?["type"] as? String == "adaptive")
        #expect(((opus["messages"] as? [[String: Any]])?.first?["content"] as? String)?.contains("東京 天気") == true && opus["stream"] == nil)
        let old = try router(.cloud(.anthropic, id: "claude-haiku-4-5")).providerSearch().get().body("x", count: 20)
        #expect(old["thinking"] == nil && old["output_config"] == nil, "a model with no thinking levels is sent none")
        let minimax = try router(.cloud(.minimax, id: "MiniMax-M3.1-Flash")).providerSearch().get()
        let body = minimax.body("x", count: 20)
        #expect(minimax.wire == .anthropic(.minimax) && (body["tools"] as? [[String: Any]])?.first?["type"] as? String == "web_search_20250305")
        #expect((body["tools"] as? [[String: Any]])?.first?["max_uses"] == nil && body["output_config"] == nil && body["thinking"] == nil, "MiniMax documents none of these")
    }

    /// The `web_search_result` fields of platform.minimax.io/docs/guides/server-tools, read 2026-11-26: a snippet in `content`, no citations.
    @Test func miniMaxsResultsKeepTheirOwnSnippet() throws {
        let reply: [String: Any] = ["content": [
            ["type": "server_tool_use", "id": "call_1", "name": "web_search", "input": ["query": "x"]],
            ["type": "web_search_tool_result", "tool_use_id": "call_1", "content": [
                ["type": "web_search_result", "title": "Example", "url": "https://example.com/m", "content": "What the page says.", "page_age": "2026-10-01"]]],
            ["type": "text", "text": "Found it."]]]
        #expect(try ProviderSearch.anthropic(reply, service: "MiniMax web search") == [SearchResult(title: "Example", url: "https://example.com/m", snippet: "What the page says.")])
    }

    @Test func openAIIsAskedOnResponsesWithASearchItMustRunAndItsSources() throws {
        let search = try router(.cloud(.openai, id: "gpt-5.6-sol")).providerSearch().get()
        let body = search.body("x", count: 20)
        #expect(search.wire == .openAIResponses && body["tool_choice"] as? String == "required" && body["store"] as? Bool == false)
        #expect((body["tools"] as? [[String: Any]])?.first?["type"] as? String == "web_search" && body["include"] as? [String] == ["web_search_call.action.sources"])
        #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "low")
        #expect(try router(.cloud(.openai, id: "gpt-6-terra")).providerSearch().get().body("x", count: 20)["reasoning"] == nil)
        let routed = try router(.cloud(.openrouter, id: "anthropic/claude-sonnet-5.5")).providerSearch().get().body("x", count: 20)
        #expect((routed["plugins"] as? [[String: Any]])?.first?["id"] as? String == "web" && (routed["plugins"] as? [[String: Any]])?.first?["engine"] as? String == "exa" && (routed["plugins"] as? [[String: Any]])?.first?["max_results"] as? Int == 10)
    }

    @Test func eachWiresDocumentedReplyBecomesTitleLinkAndSnippet() throws {
        #expect(try ProviderSearch.anthropic(claudeReply, service: "Anthropic web search") == [
            SearchResult(title: "Claude Shannon - Wikipedia", url: "https://en.wikipedia.org/wiki/Claude_Shannon",
                         snippet: "Claude Elwood Shannon (April 30, 1916 – February 24, 2001) was an American mathematician, electrical engineer, computer scientist, cryptographer and i...")])
        #expect(ProviderSearch.responses(responsesReply) == [
            SearchResult(title: "Café opens", url: "https://news.example.com/a", snippet: "A café opened."),
            SearchResult(title: "Bees", url: "https://bees.example.net/", snippet: "Bees are back."),
            SearchResult(title: "", url: "https://news.example.com/a", snippet: ""),
            SearchResult(title: "", url: "https://other.example.org/b", snippet: "")
        ], "duplicates are left to WebSearch.unique, which keeps the cited copy")
        #expect(ProviderSearch.openRouter(openRouterReply) == [SearchResult(title: "Example", url: "https://example.com/x", snippet: "The page's own words.")])
        #expect(ProviderSearch.usage(claudeReply) == TurnUsage(input: 6039, output: 931) && ProviderSearch.usage(openRouterReply) == TurnUsage(input: 120, output: 30))
    }

    @Test func claudesSearchErrorsAreTypedAndASkippedSearchIsNotAnEmptyAnswer() throws {
        func failing(_ code: String) -> [String: Any] {
            ["content": [["type": "web_search_tool_result", "tool_use_id": "s", "content": ["type": "web_search_tool_result_error", "error_code": code]]]]
        }
        #expect(throws: SearchFailure.rateLimited(service: "S", seconds: 60)) { try ProviderSearch.anthropic(failing("too_many_requests"), service: "S") }
        #expect(throws: SearchFailure.failed(service: "S", reason: "the query is too long. Use fewer words.")) { try ProviderSearch.anthropic(failing("query_too_long"), service: "S") }
        #expect(throws: SearchFailure.failed(service: "S", reason: "the search did not run (max_uses_exceeded).")) { try ProviderSearch.anthropic(failing("max_uses_exceeded"), service: "S") }
        #expect(throws: SearchFailure.self) { try ProviderSearch.anthropic(["content": [["type": "text", "text": "I know this."]]], service: "S") }
        #expect(try ProviderSearch.anthropic(["content": [["type": "web_search_tool_result", "tool_use_id": "s", "content": [Any]()]]], service: "S").isEmpty, "a search that found nothing is no error")
    }

    @Test func theSearchRequestUsesTheModelsKeyAndA429KeepsItsRetryAfter() async throws {
        let keychain = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
        try keychain.save("sk-search-ok", for: "anthropic")
        let seen = Seen()
        let ok = StubCloud.session(key: "sk-search-ok") { request, body in
            seen.add(request, body)
            return StubCloud.Reply(chunks: [String(data: try! JSONSerialization.data(withJSONObject: claudeReply), encoding: .utf8)!])
        }
        let search = try router(.cloud(.anthropic, id: "claude-opus-5-5"), keychain: keychain, session: ok).providerSearch().get()
        let clock = TurnClock()
        let results = try await TurnClock.$current.withValue(clock) { try await search.results(for: "claude shannon", count: 20) }
        #expect(results.map(\.url) == ["https://en.wikipedia.org/wiki/Claude_Shannon"] && clock.usage == TurnUsage(input: 6039, output: 931))
        let request = try #require(seen.requests.first)
        #expect(request.request.url?.absoluteString == "https://api.anthropic.com/v1/messages" && request.request.value(forHTTPHeaderField: "x-api-key") == "sk-search-ok")

        let limited = Keychain(service: "com.katipally.rick.tests.\(UUID().uuidString)")
        try limited.save("sk-search-429", for: "anthropic")
        let busy = StubCloud.session(key: "sk-search-429") { _, _ in claudeError(429, "rate_limit_error", "slow down sk-search-429", headers: ["retry-after": "12"]) }
        let refused = try router(.cloud(.anthropic, id: "claude-opus-5-5"), keychain: limited, session: busy).providerSearch().get()
        await #expect(throws: SearchFailure.rateLimited(service: "Anthropic web search", seconds: 12)) { try await refused.results(for: "x", count: 20) }
    }
}
