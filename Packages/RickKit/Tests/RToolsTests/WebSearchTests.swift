import Foundation
import os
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
        #expect(result == "web search failed: Search failed (DuckDuckGo: bot check; DuckDuckGo Lite: page format may have changed; Wikipedia: no answer). Try again in a few minutes, or fetch a specific site.")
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

    @Test func aDNSFailureFallsThroughToLiteThenWikipedia() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgLiteLive, for: lite)
        h.fetcher.serve(wikipediaLive, contentType: "application/json", for: wiki)
        h.fetcher.fail(HostUnreachableError("Could not load the page: A server with the specified hostname could not be found."), for: html)
        #expect(try await search(h).hasPrefix("Results from DuckDuckGo Lite, page 1:"))
        #expect(hosts(h) == [html, lite])
        h.fetcher.fail(HostUnreachableError("Could not load the page: A server with the specified hostname could not be found."), for: html)
        h.fetcher.fail(HostUnreachableError("Could not load the page: A server with the specified hostname could not be found."), for: lite)
        #expect(try await search(h, "other").hasPrefix("Results from Wikipedia, page 1:"))
        #expect(hosts(h).suffix(3) == [html, lite, wiki])
    }

    @Test func aTLSFailureFallsThroughAndNetworkErrorsNeverTripTheBreaker() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTMLLive, for: html)
        h.fetcher.serve(ddgLiteLive, for: lite)
        h.fetcher.fail(HostUnreachableError("Could not load the page: A TLS error caused the secure connection to fail."), for: html)
        #expect(try await search(h, "one").hasPrefix("Results from DuckDuckGo Lite, page 1:"))
        #expect(try await search(h, "two").hasPrefix("Results from DuckDuckGo, page 1:"), "no pause after a network error")
        #expect(hosts(h) == [html, lite, html])
    }

    @Test func whenEveryProviderIsUnreachableTheLineNamesEach() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for host in [html, lite, wiki] { h.fetcher.fail(HostUnreachableError("TLS"), for: host) }
        #expect(try await search(h) == "web search failed: Search failed (DuckDuckGo: connection failed; DuckDuckGo Lite: connection failed; Wikipedia: connection failed). Try again in a few minutes, or fetch a specific site.")
    }

    @Test func offlineAbortsWithoutTryingOtherProviders() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgLiteLive, for: lite)
        h.fetcher.fail(ChatError.unavailable("No internet connection."), for: html)
        #expect(try await search(h).hasSuffix("failed: No internet connection."))
        #expect(hosts(h) == [html])
    }

    @Test func anAddressGuardRefusalAbortsTheChain() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgLiteLive, for: lite)
        h.fetcher.fail(ChatError.invalidRequest("That address is not on the public web."), for: html)
        #expect(try await search(h).hasSuffix("failed: That address is not on the public web."))
        #expect(hosts(h) == [html])
    }

    @Test func cancellationPropagatesOutOfTheChain() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgLiteLive, for: lite)
        h.fetcher.fail(CancellationError(), for: html)
        await #expect(throws: CancellationError.self) { try await search(h) }
        #expect(hosts(h) == [html])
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

/// Serves one page per host. Requests to `gated` wait until `arrivals` of them are in flight.
private final class HostFetcher: Fetching {
    private let state = OSAllocatedUnfairLock(initialState: (requests: [URLRequest](), arrived: 0))
    let pages: [String: FetchedPage]
    let gated: (host: String, arrivals: Int)?
    var requests: [URLRequest] { state.withLock { $0.requests } }

    init(_ pages: [String: FetchedPage], gated: (host: String, arrivals: Int)? = nil) { self.pages = pages; self.gated = gated }

    func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage {
        let host = request.url?.host() ?? ""
        state.withLock { $0.requests.append(request); if host == gated?.host { $0.arrived += 1 } }
        if let gated, host == gated.host { for _ in 0..<100_000 where state.withLock({ $0.arrived }) < gated.arrivals { await Task.yield() } }
        return pages[host] ?? FetchedPage(status: 503, data: Data())
    }
}

private func page(_ body: String, status: Int = 200, type: String = "text/html") -> FetchedPage { FetchedPage(status: status, contentType: type, data: Data(body.utf8)) }

struct WebSearchRobustnessTests {
    private func clockedSearch() -> (TestClock, WebSearch) {
        let clock = TestClock()
        return (clock, WebSearch(now: { [clock] in clock.now() }, sleep: { [clock] in clock.sleep($0) }))
    }

    @Test func malformedMarkupIsParsedInLinearTime() throws {
        func seconds(_ html: String) -> Double {
            // This thread's own CPU time, so other work on a busy machine does not stretch it; the fastest of a few runs drops cache noise.
            (0..<3).map { _ in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                _ = try? DuckDuckGo.parse(html)
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
            }.min()!
        }
        let shapes: [(Int) -> String] = [
            { String(repeating: "<a ", count: $0 * 32_500) },
            { String(repeating: #"<a class="result__a" href="https://example.com/x">t "#, count: $0 * 2_000) + "</a>" },
        ]
        for hostile in shapes {
            let (small, large) = (seconds(hostile(1)), seconds(hostile(4)))
            // Four times the input costs about four times as much; a quadratic parse would cost sixteen.
            #expect(large < 8 * small + 0.01)
        }
    }

    @Test func titlesAndSnippetsAreCapped() async throws {
        let long = String(repeating: "x", count: 5_000)
        let html = #"<a class="result__a" href="https://example.com/a">\#(long)</a><a class="result__snippet">\#(long)</a>"#
        let (_, search) = clockedSearch()
        let text = try await search.search("long", page: 1, using: HostFetcher(["html.duckduckgo.com": page(html)]))
        #expect(text.count < 500)
    }

    @Test func bannerWordsInsideRealResultsAreNotABotCheck() throws {
        #expect(try DuckDuckGo.parse(ddgHTMLLive + "<p>challenge-form anomaly-modal</p>").results.count == 3)
        #expect(throws: SearchFailure.self) { try DuckDuckGo.parse(ddgChallenge) }
    }

    @Test func aBurstOfBlockedCallsCountsAsOneStrike() async throws {
        let (clock, search) = clockedSearch()
        let fetcher = HostFetcher(["html.duckduckgo.com": page(ddgChallenge, status: 202), "lite.duckduckgo.com": page(ddgLiteLive)], gated: ("html.duckduckgo.com", 3))
        await withTaskGroup(of: Void.self) { group in
            for query in ["a", "b", "c"] { group.addTask { _ = try? await search.search(query, page: 1, using: fetcher) } }
        }
        clock.advance(301)
        _ = try await search.search("d", page: 1, using: fetcher)
        #expect(fetcher.requests.last?.url?.host() == "lite.duckduckgo.com" && fetcher.requests.dropLast().contains { $0.url?.host() == "html.duckduckgo.com" })
        #expect(fetcher.requests.filter { $0.url?.host() == "html.duckduckgo.com" }.count == 4, "one pause of five minutes, not three strikes")
    }

    @Test func aQueueOfSearchesNeverSleepsLongerThanTheCap() async throws {
        let sleeps = OSAllocatedUnfairLock(initialState: [Double]())
        let frozen = testNow()
        let search = WebSearch(now: { frozen }, sleep: { d in sleeps.withLock { $0.append(Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) } })
        let fetcher = HostFetcher(["html.duckduckgo.com": page(ddgHTMLLive), "lite.duckduckgo.com": page(ddgLiteLive), "en.wikipedia.org": page(wikipediaLive, type: "application/json")])
        for n in 1...10 { _ = try await search.search("query \(n)", page: 1, using: fetcher) }
        #expect((sleeps.withLock { $0.max() } ?? 0) <= 5)
        #expect(fetcher.requests.count == 10)
    }

    @Test func aCancelledWaitGivesItsSlotBack() async throws {
        let cancelNext = OSAllocatedUnfairLock(initialState: false)
        let sleeps = OSAllocatedUnfairLock(initialState: [Double]())
        let frozen = testNow()
        let search = WebSearch(now: { frozen }, sleep: { d in
            if cancelNext.withLock({ $0 }) { throw CancellationError() }
            sleeps.withLock { $0.append(Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) }
        })
        let fetcher = HostFetcher(["html.duckduckgo.com": page(ddgHTMLLive)])
        _ = try await search.search("one", page: 1, using: fetcher)
        cancelNext.withLock { $0 = true }
        await #expect(throws: CancellationError.self) { try await search.search("two", page: 1, using: fetcher) }
        cancelNext.withLock { $0 = false }
        _ = try await search.search("three", page: 1, using: fetcher)
        #expect(sleeps.withLock { $0 } == [1.5], "the cancelled call left no gap in the queue")
    }

    @Test func aTokenBelongsToOneProviderAndOneQuery() async throws {
        let (clock, search) = clockedSearch()
        let htmlPage = ddgHTMLLive.replacingOccurrences(of: "4-100000000000000000000000000000000000000", with: "4-HTMLTOKEN")
        let first = HostFetcher(["html.duckduckgo.com": page(htmlPage)])
        _ = try await search.search("Swift", page: 1, using: first)
        clock.advance(1)
        let second = HostFetcher(["html.duckduckgo.com": page("down", status: 503), "lite.duckduckgo.com": page(ddgLiteLive)])
        _ = try await search.search("Swift", page: 2, using: second)
        let sentToLite = second.requests.filter { $0.url?.host() == "lite.duckduckgo.com" }.compactMap { $0.httpBody.flatMap { String(data: $0, encoding: .utf8) } }
        #expect(sentToLite.count == 2 && !sentToLite.contains { $0.contains("HTMLTOKEN") })
        _ = try await search.search("swift", page: 3, using: first)
        #expect(first.requests.count == 3, "another spelling of the query has no token yet: page one is fetched first")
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
