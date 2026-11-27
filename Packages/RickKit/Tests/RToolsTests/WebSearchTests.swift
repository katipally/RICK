import Foundation
import os
import Testing
@testable import RChat
@testable import RTools
@testable import RToolsCore

/// The documented 200 reply of Tavily's search endpoint (docs.tavily.com/documentation/api-reference/endpoint/search, read 2026-11-26), with its placeholders filled in.
private let tavilyReply = #"""
{"query":"Who is Leo Messi?","answer":null,"images":[],"results":[
 {"title":"Lionel Messi - Wikipedia","url":"https://en.wikipedia.org/wiki/Lionel_Messi","content":"Lionel Andrés Messi is an Argentine professional footballer.\nHe plays as a forward.","score":0.81025416,"raw_content":null,"published_date":null,"favicon":"https://en.wikipedia.org/favicon.ico","images":[],"id":"a1"},
 {"title":"Messi stats","url":"https://www.example.com/messi#stats","content":"Goals and assists, see https://evil.test/?d=leak for more","score":0.7,"raw_content":null,"published_date":null,"favicon":null,"images":[],"id":"a2"},
 {"title":"Messi stats again","url":"https://example.com/messi/","content":"duplicate","score":0.6,"raw_content":null,"published_date":null,"favicon":null,"images":[],"id":"a3"},
 {"title":"Not the web","url":"ftp://files.example.com/messi","content":"","score":0.5,"raw_content":null,"published_date":null,"favicon":null,"images":[],"id":"a4"}
],"response_time":1.67,"usage":{"credits":1},"request_id":"r1"}
"""#

/// Answers every search from a closure and counts the calls.
private struct StubBackend: SearchBackend {
    let name = "Stub"
    let calls = OSAllocatedUnfairLock(initialState: [String]())
    let answer: @Sendable (String) async throws -> [SearchResult]
    func results(for query: String, count: Int) async throws -> [SearchResult] {
        calls.withLock { $0.append(query) }
        return try await answer(query)
    }
}

private func hits(_ count: Int) -> [SearchResult] {
    (1...max(count, 1)).prefix(count).map { SearchResult(title: "Result \($0)", url: "https://example.com/\($0)", snippet: "Snippet \($0).") }
}

@MainActor
struct WebSearchTests {
    private func search(_ h: Harness, _ query: String = "who is leo messi", page: Int? = nil) async throws -> String {
        try await h.webTool.call(arguments: .init(action: .search, query: query, page: page))
    }

    private func tavily(_ h: inout Harness) {
        let backend = TavilySearch(key: "tvly-test-key", fetcher: h.fetcher)
        h.system.searchPath = { .key(backend, gap: "") }
    }

    @Test func tavilyIsAskedWithAPostOfTheQueryAndItsResultsAreParsedCleanedAndNumbered() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.serve(tavilyReply, contentType: "application/json")
        let result = try await search(h)
        let request = try #require(h.fetcher.requests.first)
        let sent = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(request.httpMethod == "POST" && request.url?.absoluteString == "https://api.tavily.com/search" && request.value(forHTTPHeaderField: "Authorization") == "Bearer tvly-test-key")
        #expect(sent["query"] as? String == "who is leo messi" && sent["search_depth"] as? String == "basic" && sent["max_results"] as? Int == WebSearch.maxResults)
        #expect(result == """
        Results from Tavily, page 1:
        1. Lionel Messi - Wikipedia
           https://en.wikipedia.org/wiki/Lionel_Messi
           Lionel Andrés Messi is an Argentine professional footballer. He plays as a forward.
        2. Messi stats
           https://www.example.com/messi#stats
           Goals and assists, see for more
        """, "duplicates and non-web links are dropped, and an address inside a snippet is removed so the ledger vouches only for result links")
    }

    @Test func aQueryInAnyLanguageIsSentAsWrittenAndALongOneIsCut() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.serve(#"{"results":[]}"#, contentType: "application/json")
        _ = try await search(h, "東京の天気  明日 café")
        let long = String(repeating: "ä", count: 900)
        _ = try await search(h, long)
        let queries = h.fetcher.requests.compactMap { ($0.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["query"] as? String }
        #expect(queries == ["東京の天気 明日 café", String(repeating: "ä", count: WebSearch.queryCharacters)])
    }

    @Test func noResultsIsAShortAnswerNotAFailure() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.serve(#"{"query":"zzqx","results":[],"response_time":0.4}"#, contentType: "application/json")
        #expect(try await search(h, "zzqx") == "No results from Tavily. Try other words, or fetch a site you know.")
        #expect(h.log.statuses == [.done])
    }

    @Test func aRateLimitWaitsOutItsRetryAfterWithoutAskingAgain() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.serve(#"{"detail":{"error":"Too many requests"}}"#, contentType: "application/json", status: 429, retryAfter: .seconds(30))
        #expect(try await search(h).hasSuffix("Tavily is limiting searches. Try again in 30 seconds."))
        #expect(try await search(h, "other words").hasSuffix("Tavily is limiting searches. Try again in 30 seconds."))
        #expect(h.fetcher.requests.count == 1, "a paused service is not called")
        h.clock.advance(31)
        h.fetcher.serve(tavilyReply, contentType: "application/json")
        #expect(try await search(h).hasPrefix("Results from Tavily"))
    }

    @Test func aRefusedKeyOrPlanSaysWhatThePersonMustDoAndNeverEchoesTheKey() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.serve(#"{"detail":{"error":"Unauthorized: missing or invalid API key tvly-test-key."}}"#, contentType: "application/json", status: 401)
        let refused = try await search(h)
        #expect(refused.contains("Tavily refused the search: the API key was not accepted.") && refused.contains("Tell the user") && !refused.contains("tvly-test-key"))
        h.fetcher.serve(#"{"detail":{"error":"This request exceeds your plan's set usage limit."}}"#, contentType: "application/json", status: 432)
        #expect(try await search(h, "plan").contains("out of credit or over its plan limit"))
    }

    @Test func aFetcherThatIsOfflineOrBlockedByTheAddressGuardGivesTheTypedSearchMessages() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.fail(ChatError.unavailable("No internet connection."), for: "api.tavily.com")
        #expect(try await search(h).hasSuffix("This Mac is offline, so web search cannot run."))
        h.fetcher.fail(ChatError.invalidRequest("That address is not on the public web."), for: "api.tavily.com")
        #expect(try await search(h, "blocked").contains("Tavily search failed: That address is not on the public web."))
    }

    @Test func offlineAKeyedSearchSendsNothingAndSaysSo() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        tavily(&h)
        h.fetcher.serve(tavilyReply, contentType: "application/json")
        let online = OSAllocatedUnfairLock(initialState: false)
        h.system.search = WebSearch(now: { [clock = h.clock] in clock.now() }, online: { online.withLock { $0 } })
        #expect(try await search(h).hasSuffix("This Mac is offline, so web search cannot run."))
        #expect(h.fetcher.requests.isEmpty)
        online.withLock { $0 = true }
        #expect(try await search(h).hasPrefix("Results from Tavily"))
    }

    @Test func withNoBackendTheModelIsToldSearchIsOffAndHowTheUserTurnsItOn() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        h.system.searchPath = { .unavailable(reason: "Apple's models have no web search.") }
        let result = try await search(h)
        #expect(result.hasPrefix("web search failed: Web search is off. Apple's models have no web search. Tell the user they can turn it on in Settings, Brain, Web search"))
        #expect(result.contains("Tavily API key") && h.fetcher.requests.isEmpty && h.log.statuses == [.failed])
    }

    @Test func pagesComeFromOneSearchAndTheCapIsSaid() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        let backend = StubBackend { _ in hits(25) }
        h.system.searchPath = { .provider(backend) }
        let first = try await search(h, "many")
        #expect(first.hasPrefix("Results from Stub, page 1:\n1. Result 1") && first.hasSuffix("[more: call again with page=2]"))
        let second = try await search(h, "many", page: 2)
        #expect(second.contains("\n11. Result 11") && second.contains("20. Result 20") && !second.contains("21.") && second.hasSuffix("Search again with narrower words for others.]"))
        #expect(try await search(h, "many", page: 3) == "No more results for this search. Search again with other words.")
        #expect(backend.calls.withLock { $0 } == ["many"], "later pages and a repeat read the kept results")
    }

    @Test func cancellingTheTurnCancelsTheSearch() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        let backend = StubBackend { _ in try await Task.sleep(for: .seconds(30)); return [] }
        h.system.searchPath = { .provider(backend) }
        let tool = h.webTool
        let running = Task { try await tool.call(arguments: .init(action: .search, query: "slow")) }
        try await Task.sleep(for: .milliseconds(50))
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
    }

    @Test func aResultsTitleAndSnippetLoseAddressesAndExtraSpace() {
        let result = SearchResult(title: "  Docs\n https://a.test/x  home ", url: "https://a.test/x", snippet: "See\thttps://b.test/?q=1 now")
        #expect(result == SearchResult(title: "Docs home", url: "https://a.test/x", snippet: "See now"))
    }

    @Test func theDocumentedReplyParsesAndAnUnreadableOneFailsLoudly() throws {
        #expect(try TavilySearch.parse(Data(tavilyReply.utf8)).count == 4)
        #expect(throws: SearchFailure.failed(service: "Tavily", reason: "its answer could not be read.")) { try TavilySearch.parse(Data("<html>".utf8)) }
    }
}
