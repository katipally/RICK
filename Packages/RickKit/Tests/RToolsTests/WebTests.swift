import Foundation
import Testing
@testable import RChat
@testable import RTools

private let articleHTML = """
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Swift &amp; Actors &mdash; Notes</title>
<style>body { color: red } p::after { content: "<b>" }</style>
<script type="text/javascript">var x = "<p>not text</p>"; if (a < b && c > d) { document.write('<b>') }</script>
</head><body class='home'>
<!-- <p>hidden comment</p> -->
<nav><a href="/">Home</a> <a href="/about">About</a></nav>
<h1>Concurrency</h1>
<p>Swift&nbsp;6 adds <b>data-race</b> safety.<br>Second&#32;line &#x2014; &copy; 2026 &unknown; AT&T</p>
<ul><li>First</li><li>Second <a href="https://x.test?a=1&b=2" title="a > b">link</a></li></ul>
<noscript>Enable JavaScript</noscript>
<svg><text>vector</text></svg>
<table><tr><td>Cell A</td><td>Cell B</td></tr></table>
<pre>  keep
  this</pre>
</body></html>
"""

private let ddgHTML = """
<html><body><div id="links" class="results">
<div class="result results_links results_links_deep web-result">
 <div class="links_main links_deep result__body">
  <h2 class="result__title"><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fdeveloper.apple.com%2Fdocumentation%2Fswift&amp;rut=abc">Swift <b>Concurrency</b> &amp; Actors | Apple</a></h2>
  <a class="result__snippet" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fdeveloper.apple.com%2Fdocumentation%2Fswift&amp;rut=abc">Write <b>concurrent</b> code &mdash; with async/await.</a>
 </div>
</div>
<div class="result result--ad"><h2 class="result__title"><a class="result__a" href="https://duckduckgo.com/y.js?ad_provider=bingv7aa&amp;u3=x">Sponsored thing</a></h2>
 <a class="result__snippet" href="x">Buy now</a></div>
<div class="result results_links web-result">
  <h2 class="result__title"><a rel='nofollow' href='https://www.swift.org/blog/' class='result__a other'>Swift.org Blog</a></h2>
</div>
<div class="result results_links web-result">
  <h2 class="result__title"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fen.wikipedia.org%2Fwiki%2FSwift_%28programming_language%29&amp;rut=zz">Swift (programming language)</a></h2>
  <div class="result__snippet">General-purpose language by Apple.</div>
</div>
</div></body></html>
"""

struct HTMLTextTests {
    @Test func stripsMarkupScriptsAndCommentsAndDecodesEntities() {
        let (title, text) = HTMLText.plain(articleHTML)
        #expect(title == "Swift & Actors \u{2014} Notes")
        #expect(text == """
        Home About

        Concurrency

        Swift 6 adds data-race safety.
        Second line \u{2014} © 2026 &unknown; AT&T

        - First
        - Second link

        Cell A Cell B

        keep
        this
        """)
        #expect(!text.contains("hidden") && !text.contains("color") && !text.contains("document.write") && !text.contains("vector") && !text.contains("Enable JavaScript"))
    }

    @Test func survivesBrokenAndHugeInput() {
        #expect(HTMLText.plain("").text.isEmpty)
        #expect(HTMLText.plain("<p>unclosed <b>tag").text == "unclosed tag")
        #expect(HTMLText.plain("a < b and c > d").text == "a < b and c > d")
        #expect(HTMLText.plain("<script>never closed").text.isEmpty)
        #expect(HTMLText.plain("<div a='>'>x</div>").text == "x")
        let huge = String(repeating: "<p>line <b>bold</b> &amp; more</p>\n", count: 40_000)
        let start = ContinuousClock.now
        #expect(HTMLText.plain(huge).text.hasPrefix("line bold & more"))
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}

struct SearchParsingTests {
    @Test func parsesTitlesLinksAndSnippetsSkippingAds() throws {
        #expect(try DuckDuckGo.parse(ddgHTML).results == [
            SearchResult(title: "Swift Concurrency & Actors | Apple", url: "https://developer.apple.com/documentation/swift", snippet: "Write concurrent code \u{2014} with async/await."),
            SearchResult(title: "Swift.org Blog", url: "https://www.swift.org/blog/", snippet: ""),
            SearchResult(title: "Swift (programming language)", url: "https://en.wikipedia.org/wiki/Swift_(programming_language)", snippet: "General-purpose language by Apple.")
        ])
    }

    @Test func aBotChallengeIsABlock() {
        #expect(throws: SearchFailure.blocked) { try DuckDuckGo.parse(ddgChallenge) }
    }

    @Test func unknownMarkupFailsLoudlyAndNoResultsIsNotAnError() throws {
        #expect(throws: SearchFailure.unreadable) { try DuckDuckGo.parse("<html><body><div class='x'>Something else entirely</div></body></html>") }
        #expect(try DuckDuckGo.parse(ddgHTMLNoResults).results.isEmpty && DuckDuckGo.parse(ddgLiteNoResults).results.isEmpty)
    }

    @Test func parsesTheRealHTMLPage() throws {
        let parsed = try DuckDuckGo.parse(ddgHTMLLive)
        #expect(parsed.results.map(\.url) == [
            "https://docs.swift.org/latest/documentation/the-swift-programming-language/concurrency/",
            "https://developer.apple.com/documentation/swift/actor",
            "https://www.hackingwithswift.com/quick-start/concurrency/what-is-an-actor-and-why-does-swift-have-them"
        ])
        #expect(parsed.results[0].title == "Concurrency - Documentation" && parsed.results[0].snippet.hasPrefix("You use actors and isolation"))
        #expect(parsed.results.allSatisfy { !$0.snippet.isEmpty && !$0.snippet.contains("<") })
        #expect(parsed.token?.hasPrefix("4-") == true)
    }

    @Test func parsesTheRealLitePage() throws {
        let parsed = try DuckDuckGo.parse(ddgLiteLive)
        #expect(parsed.results.count == 3 && parsed.results[1].title == "Actor | Apple Developer Documentation" && parsed.results[1].url == "https://developer.apple.com/documentation/swift/actor")
        #expect(parsed.results.allSatisfy { !$0.snippet.isEmpty } && parsed.token != nil)
    }

    @Test func parsesWikipediaAndBuildsArticleLinks() throws {
        let parsed = try Wikipedia.parse(wikipediaLive)
        #expect(parsed.results.map(\.url) == ["https://en.wikipedia.org/wiki/Swift_(programming_language)", "https://en.wikipedia.org/wiki/List_of_C-family_programming_languages", "https://en.wikipedia.org/wiki/Mojo_(programming_language)"])
        #expect(parsed.results[0].snippet.hasPrefix("Swift is a high-level") && !parsed.results[0].snippet.contains("<span"))
        #expect(try Wikipedia.parse(#"{"query":{"search":[]}}"#).results.isEmpty)
        #expect(throws: SearchFailure.unreadable) { try Wikipedia.parse(#"{"error":{"code":"x"}}"#) }
        #expect(throws: SearchFailure.unreadable) { try Wikipedia.parse("<html>") }
    }

    @Test func formEncodingKeepsPlusAndAmpersandInsideTheQuery() {
        #expect(SearchProvider.formEncoded([("q", "c++ & rust"), ("b", "")]) == "q=c%2B%2B%20%26%20rust&b=")
    }
}

@MainActor
struct WebToolTests {
    @Test func fetchReturnsTitleUrlAndReadableText() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(articleHTML)
        let result = try await h.webTool.call(arguments: .init(action: .fetch, url: "https://example.com/post"))
        #expect(result.hasPrefix("Swift & Actors \u{2014} Notes\nhttps://example.com/post\n\nHome About"))
        #expect(h.presenter.asked.isEmpty && h.fetcher.urls.map(\.absoluteString) == ["https://example.com/post"])
        _ = try await h.webTool.call(arguments: .init(action: .fetch, url: "example.org"))
        #expect(h.fetcher.urls.last?.absoluteString == "https://example.org")
    }

    @Test func longPagesPaginateFromOneFetch() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve("<p>" + String(repeating: "word ", count: 5000) + "</p>")
        let tool = h.webTool
        let first = try await tool.call(arguments: .init(action: .fetch, url: "https://example.com/long"))
        #expect(first.contains("[more available:") && first.count < Page.characters + 200)
        let next = try await tool.call(arguments: .init(action: .fetch, url: "https://example.com/long", offset: 6000))
        #expect(!next.isEmpty && next != first)
        #expect(h.fetcher.urls.count == 1, "following pages come from the cached text")
    }

    @Test func plainTextAndJSONPassThroughOthersAreRefused() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(#"{"a": "<b>1</b>"}"#, contentType: "application/json")
        #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://api.test/x")).hasSuffix(#"{"a": "<b>1</b>"}"#))
        h.fetcher.serve("%PDF-1.7", contentType: "application/pdf")
        #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://api.test/y")).contains("Not a text page"))
        h.fetcher.serve("gone", status: 404)
        #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://api.test/z")).contains("HTTP 404"))
        h.fetcher.serve("<p>big</p>", truncated: true)
        #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://api.test/t")).contains("page cut at"))
    }

    @Test func localAndNonWebAddressesNeverReachTheNetwork() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve("secret")
        for url in ["http://localhost:8080", "http://127.0.0.1/admin", "http://192.168.1.1", "http://10.0.0.5/x", "https://router.local/", "file:///etc/passwd", "ftp://x.test", "http://[::1]/", "", "http://169.254.169.254/latest"] {
            #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: url)).contains("public http or https"), "\(url)")
        }
        #expect(h.fetcher.urls.isEmpty)
        #expect(WebGuard.allows(URL(string: "https://172.32.0.1")!) && !WebGuard.allows(URL(string: "http://172.16.0.1")!))
        #expect(WebGuard.allows(URL(string: "https://8.8.8.8")!) && WebGuard.allows(URL(string: "https://swift.org")!))
    }

    @Test func searchFormatsTopResults() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(ddgHTML)
        let result = try await h.webTool.call(arguments: .init(action: .search, query: "swift concurrency"))
        #expect(result == """
        Results from DuckDuckGo, page 1:
        1. Swift Concurrency & Actors | Apple
           https://developer.apple.com/documentation/swift
           Write concurrent code \u{2014} with async/await.
        2. Swift.org Blog
           https://www.swift.org/blog/
        3. Swift (programming language)
           https://en.wikipedia.org/wiki/Swift_(programming_language)
           General-purpose language by Apple.
        """)
        #expect(try await h.webTool.call(arguments: .init(action: .search)).contains("query"))
    }

    @Test func searchSurfacesOfflineAndParseFailuresAsShortResults() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(try await h.webTool.call(arguments: .init(action: .search, query: "x")) == "No internet connection.")
        h.fetcher.serve("<html>layout changed</html>")
        let failure = try await h.webTool.call(arguments: .init(action: .search, query: "x"))
        #expect(failure.contains("format may have changed") && !failure.contains("\n"))
        #expect(h.log.statuses == [.failed, .failed])
    }

    @Test func theLiveSessionIsEphemeralCookieFreeAndAnonymous() {
        let config = LiveFetcher.configuration()
        #expect(config.httpCookieAcceptPolicy == .never && config.httpShouldSetCookies == false && config.httpCookieStorage == nil && config.urlCache == nil)
        let headers = (config.httpAdditionalHeaders as? [String: String]) ?? [:]
        #expect(headers.keys.allSatisfy { !["Cookie", "Authorization", "Referer", "X-Forwarded-For"].contains($0) })
        #expect(headers["User-Agent"]?.contains(NSUserName()) == false && headers["User-Agent"]?.contains(Host.current().localizedName ?? "~") == false)
    }

    @Test func numericAndMappedAddressFormsAreJudgedByWhatTheyResolveTo() {
        for url in ["http://127.1/", "http://0x7f.0.0.1/", "http://2130706433/", "http://017700000001/", "http://10.1/", "http://localhost./", "http://LOCALHOST/",
                    "http://[::ffff:127.0.0.1]/", "http://[0:0:0:0:0:0:0:1]/", "http://[::127.0.0.1]/", "http://[::ffff:7f00:1]/", "http://[64:ff9b::a00:1]/",
                    "http://[2002:c0a8:101::1]/", "http://[fe80::1]/", "http://[fd00::1]/", "http://[ff02::1]/", "http://100.64.0.1/", "http://0.0.0.0/"] {
            #expect(!WebGuard.allows(URL(string: url)!), "\(url)")
        }
        for url in ["https://8.8.8.8/", "https://[2606:4700:4700::1111]/", "https://[2001:db8::1]/", "https://example.com./"] {
            #expect(WebGuard.allows(URL(string: url)!), "\(url)")
        }
    }

    @Test func namesThatResolveInsideTheNetworkAreRefused() async {
        #expect(await !WebGuard.resolvesPublic(URL(string: "http://localhost/")!))
        #expect(await !WebGuard.resolvesPublic(URL(string: "http://localhost./")!))
        #expect(await !WebGuard.resolvesPublic(URL(string: "http://127.1/")!))
        #expect(await WebGuard.resolvesPublic(URL(string: "https://8.8.8.8/")!))
    }

    @Test func aBlockedRedirectIsAnErrorNotAnEmptyPage() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve("", status: 302)
        #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://example.com")).contains("redirected somewhere"))
    }
}
