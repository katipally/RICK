import Foundation
import Testing
@testable import RChat
@testable import RTools

private let html = "html.duckduckgo.com", lite = "lite.duckduckgo.com", wiki = "en.wikipedia.org"

private func seconds(_ duration: Duration) -> Double { Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
private func body(_ request: URLRequest) -> String { request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "" }

@MainActor
struct WebSearchTests {
    private func search(_ h: Harness, _ query: String = "swift concurrency actors", page: Int? = nil) async throws -> String {
        try await h.webTool.call(arguments: .init(action: .search, query: query, page: page))
    }

    private func hosts(_ h: Harness) -> [String] { h.fetcher.requests.compactMap { $0.url?.host() } }

    @Test func duckDuckGoIsAskedFirstWithAnHonestFormPost() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive)
        let result = try await search(h, "c++ actors")
        #expect(result.hasPrefix("Results from DuckDuckGo, page 1:\n1. Concurrency - Documentation\n   https://docs.swift.org/"))
        let request = try #require(h.fetcher.requests.first)
        #expect(request.httpMethod == "POST" && request.url?.absoluteString == "https://html.duckduckgo.com/html/")
        #expect(body(request) == "q=c%2B%2B%20actors&kl=wt-wt&b=")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(request.value(forHTTPHeaderField: "Origin") == "https://html.duckduckgo.com" && request.value(forHTTPHeaderField: "Referer") == "https://html.duckduckgo.com/")
        #expect(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Rick/") == true && request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.timeoutInterval <= 10 && hosts(h) == [html])
    }

    @Test func aBotCheckFallsThroughToLiteThenWikipedia() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgChallenge, for: html)
        h.fetcher.serve(ddgLiteLive, for: lite)
        #expect(try await search(h).hasPrefix("Results from DuckDuckGo Lite, page 1:"))
        #expect(hosts(h) == [html, lite])
        h.fetcher.serve(ddgChallenge, status: 202, for: lite)
        h.fetcher.serve(wikipediaLive, contentType: "application/json", for: wiki)
        let result = try await search(h, "swift programming language")
        #expect(result.hasPrefix("Results from Wikipedia, page 1:\n1. Swift (programming language)\n   https://en.wikipedia.org/wiki/Swift_(programming_language)"))
        let request = try #require(h.fetcher.requests.last)
        #expect(request.httpMethod != "POST" && request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Rick/") == true)
    }

    @Test func aProviderThatBlockedIsSkippedWithGrowingBackoff() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgChallenge, status: 202, for: html)
        h.fetcher.serve(ddgLiteLive, for: lite)
        _ = try await search(h, "one")
        _ = try await search(h, "two")
        #expect(hosts(h) == [html, lite, lite], "paused for the first five minutes")
        h.clock.advance(301)
        _ = try await search(h, "three")
        #expect(hosts(h).suffix(2) == [html, lite])
        h.clock.advance(301)
        _ = try await search(h, "four")
        #expect(hosts(h).suffix(1) == [lite], "second strike doubles the pause")
        h.clock.advance(300)
        _ = try await search(h, "five")
        #expect(hosts(h).suffix(2) == [html, lite])
    }

    @Test func emptyAndUnreadableAnswersFallThroughWithoutPausing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLNoResults, for: html)
        h.fetcher.serve(ddgLiteNoResults, for: lite)
        h.fetcher.serve(#"{"query":{"search":[]}}"#, contentType: "application/json", for: wiki)
        #expect(try await search(h, "zxqv") == "No results.")
        #expect(try await search(h, "zxqv", page: 2) == "No more results.")
        #expect(hosts(h) == [html, lite, wiki, html, lite, wiki])
        h.fetcher.serve("<html>new layout</html>", for: html)
        h.fetcher.serve(ddgLiteLive, for: lite)
        #expect(try await search(h, "other").hasPrefix("Results from DuckDuckGo Lite"))
    }

    @Test func whenEverythingFailsTheErrorIsOneLine() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgChallenge, for: html)
        h.fetcher.serve("<html>layout changed</html>", for: lite)
        h.fetcher.serve("nope", status: 503, for: wiki)
        let result = try await search(h)
        #expect(result == "Search failed (DuckDuckGo: bot check; DuckDuckGo Lite: page format may have changed; Wikipedia: no answer). Try again in a few minutes, or fetch a specific site.")
        let again = try await search(h, "later")
        #expect(again.contains("DuckDuckGo: paused after a failure") && !again.contains("\n"))
    }

    @Test func transientFailuresRetryOnceWithJitterThenFallThrough() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive, for: html)
        h.fetcher.serve(ddgLiteLive, for: lite)
        h.fetcher.fail(TransientFetchError("The site took too long to answer."), for: html)
        #expect(try await search(h).hasPrefix("Results from DuckDuckGo, page 1:"))
        #expect(hosts(h) == [html, html])
        let pause = try #require(h.clock.sleeps.map(seconds).first { $0 >= 0.3 })
        #expect((0.3...0.9).contains(pause))
        h.fetcher.fail(TransientFetchError("The connection dropped."), times: 2, for: html)
        #expect(try await search(h, "next").hasPrefix("Results from DuckDuckGo Lite"))
        #expect(hosts(h).suffix(3) == [html, html, lite])
        h.fetcher.serve("busy", status: 502, for: html)
        h.clock.advance(60)
        _ = try await search(h, "third")
        #expect(hosts(h).suffix(3) == [html, html, lite], "a server error is retried like a dropped connection, and never pauses the provider")
    }

    @Test func repeatedQueriesComeFromTheCacheForTenMinutes() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive)
        let first = try await search(h, "Swift  Concurrency")
        #expect(try await search(h, " swift concurrency ") == first && h.fetcher.requests.count == 1)
        h.clock.advance(599)
        _ = try await search(h, "swift concurrency")
        #expect(h.fetcher.requests.count == 1)
        h.clock.advance(2)
        _ = try await search(h, "swift concurrency")
        #expect(h.fetcher.requests.count == 2)
        h.fetcher.serve(ddgHTMLNoResults)
        h.fetcher.serve(#"{"query":{"search":[]}}"#, contentType: "application/json", for: wiki)
        _ = try await search(h, "nothing here")
        _ = try await search(h, "nothing here")
        #expect(h.fetcher.requests.count == 2 + 6, "empty answers are not cached")
    }

    @Test func rapidCallsToOneProviderAreSpacedOut() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive)
        _ = try await search(h, "one")
        #expect(h.clock.sleeps.isEmpty)
        _ = try await search(h, "two")
        #expect(h.clock.sleeps.map(seconds).first.map { abs($0 - 1.5) < 0.01 } == true)
        h.clock.advance(10)
        let before = h.clock.sleeps.count
        _ = try await search(h, "three")
        #expect(h.clock.sleeps.count == before, "an idle provider is not delayed")
    }

    @Test func laterPagesReuseTheTokenFromThePageBeforeAndKeepCounting() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive, for: html)
        _ = try await search(h)
        h.fetcher.serve(ddgHTMLPage2, for: html)
        let second = try await search(h, page: 2)
        #expect(second.hasPrefix("Results from DuckDuckGo, page 2:\n11. ") && second.contains("\n12. "))
        let request = try #require(h.fetcher.requests.last)
        #expect(h.fetcher.requests.count == 2)
        #expect(body(request) == "q=swift%20concurrency%20actors&kl=wt-wt&s=10&dc=11&nextParams=&v=l&o=json&api=d.js&vqd=4-100000000000000000000000000000000000000")
        let cold = try await search(h, "fresh query", page: 2)
        #expect(cold.contains("page 2") && h.fetcher.requests.count == 4, "no token yet: page one is fetched first")
        _ = try await search(h, page: 3)
        #expect(body(h.fetcher.requests.last!).contains("&s=25&dc=26&"))
    }

    @Test func wikipediaPagesThroughItsOwnOffset() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgChallenge, for: html)
        h.fetcher.serve(ddgChallenge, for: lite)
        h.fetcher.serve(wikipediaLive, contentType: "application/json", for: wiki)
        _ = try await search(h, "swift programming language", page: 3)
        let url = try #require(h.fetcher.requests.last?.url?.absoluteString)
        #expect(url.contains("sroffset=20") && url.contains("srsearch=swift%20programming%20language"))
    }

    @Test func resultsAreDedupedByPage() {
        let results = ["https://www.Example.com/a/", "http://example.com/a#top", "https://example.com/b", "https://example.com/a"].map { SearchResult(title: "t", url: $0, snippet: "") }
        #expect(WebSearch.unique(results).map(\.url) == ["https://www.Example.com/a/", "https://example.com/b"])
    }

    @Test func aRedirectedSearchIsNotTreatedAsAnAnswer() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve("", status: 302)
        #expect(try await search(h).contains("Search failed"))
    }

    @Test func longQueriesAreCut() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive)
        _ = try await search(h, String(repeating: "word ", count: 300))
        #expect(body(h.fetcher.requests[0]).count < 700)
    }
}

/// Opt-in: `RICK_WEB_LIVE=1 swift test --filter LiveSearch` asks every provider one real question.
struct LiveSearchTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_WEB_LIVE"] == "1"), arguments: SearchProvider.chain.map(\.name))
    func providerAnswers(name: String) async throws {
        let provider = try #require(SearchProvider.chain.first { $0.name == name })
        try await Task.sleep(for: .seconds(3))
        let page = try await LiveFetcher().fetch(provider.request("swift programming language", 1, nil), maxBytes: 400_000)
        #expect(page.status == 200, "\(name) answered HTTP \(page.status)")
        let parsed = try provider.parse(WebTool.decode(page.data, contentType: page.contentType))
        #expect(parsed.results.count >= 3, "\(name) returned \(parsed.results.count) results")
        #expect(parsed.results.allSatisfy { $0.url.hasPrefix("http") && !$0.title.isEmpty })
    }
}
