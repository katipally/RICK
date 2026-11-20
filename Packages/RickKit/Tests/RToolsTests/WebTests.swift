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

private let leadSentence = "The Eiffel Tower is a wrought-iron lattice tower on the Champ de Mars in Paris, France, and it was built from 1887 to 1889 as the centerpiece of the 1889 World's Fair."

private func navHeavyPage(sentences: Int = 3) -> String {
    let menu = (0..<150).map { #"<li><a href="/wiki/Menu_\#($0)">Menu entry \#($0)</a></li>"# }.joined()
    let languages = (0..<120).map { #"<li class="interlanguage-link"><a href="https://x.test/lang/\#($0)">Language \#($0)</a></li>"# }.joined()
    let body = (0..<sentences).map { "<p>" + leadSentence + " Part \($0) follows.</p>" }.joined()
    return """
    <html><head><title>Eiffel Tower - Wikipedia</title></head><body class="skin-vector">
    <header class="vector-header"><nav id="p-personal"><ul><li><a href="/login">Log in</a></li><li><a href="/create">Create account</a></li></ul></nav></header>
    <div id="mw-navigation"><nav id="vector-main-menu"><ul>\(menu)</ul></nav></div>
    <div class="vector-toc"><div id="toc"><ul><li><a href="#h">Contents entry</a></li></ul></div></div>
    <main id="content" role="main"><header class="mw-body-header"><h1>Eiffel Tower</h1><div class="vector-menu"><ul>\(languages)</ul></div></header>
    \(body)
    <div class="navbox"><a href="/a">Navbox one</a> <a href="/b">Navbox two</a></div>
    <aside><p>Related sidebar text</p></aside>
    </main>
    <footer><ul><li><a href="/privacy">Privacy policy</a></li><li><a href="/about">About Wikipedia</a></li></ul></footer>
    </body></html>
    """
}

struct ArticleTextTests {
    @Test func aNavHeavyPageKeepsItsArticleAndDropsEveryMenu() {
        let (title, text) = HTMLText.article(navHeavyPage())
        #expect(title == "Eiffel Tower - Wikipedia")
        #expect(text.hasPrefix("The Eiffel Tower is a wrought-iron lattice tower"))
        for gone in ["Log in", "Create account", "Menu entry", "Language 3", "Contents entry", "Navbox", "Related sidebar", "Privacy policy", "About Wikipedia"] { #expect(!text.contains(gone), "\(gone)") }
        #expect(text.contains("built from 1887 to 1889") && text.contains("Part 2 follows.") && text.count < 800)
        #expect(HTMLText.plain(navHeavyPage()).text.contains("Menu entry 149"), "plain keeps everything")
    }

    @Test func roleMainAndArticleCountAsTheMainContent() {
        let body = String(repeating: "Real words here. ", count: 30)
        #expect(HTMLText.article("<div>Side links</div><div role=\"main\"><p>\(body)</p></div><div>Elsewhere</div>").text == body.trimmingCharacters(in: .whitespaces))
        #expect(HTMLText.article("<p>Teaser</p><article><p>\(body)</p></article>").text == body.trimmingCharacters(in: .whitespaces))
    }

    @Test func aTinyMainDoesNotHideTheRestOfThePage() {
        let page = "<main><p>Skip to content</p></main><div>" + String(repeating: "The actual page text lives outside it. ", count: 20) + "</div>"
        #expect(HTMLText.article(page).text.contains("The actual page text lives outside it."))
    }

    @Test func navigationRolesAndNamedMenusAreDroppedWithoutAMainElement() {
        let text = HTMLText.article("""
        <div role="navigation">Role nav</div><div class="top menu">Named menu</div><div id="sidebar">Side</div><div class="menu-item-text">Kept class</div>
        <p>Body paragraph.</p><div aria-label="x" role='contentinfo'>Contact info</div>
        """).text
        #expect(text == "Kept class\n\nBody paragraph.")
    }

    @Test func aBlockThatIsAllLinksIsCollapsedButAShortOneIsNot() {
        let many = (0..<8).map { #"<a href="/x/\#($0)">Topic \#($0)</a>"# }.joined(separator: " ")
        let text = HTMLText.article("<p>Intro text.</p><div>\(many)</div><p>See <a href=\"/a\">this</a> and <a href=\"/b\">that</a> page.</p><div><a href=\"/c\">Only</a> <a href=\"/d\">two</a></div>").text
        #expect(text == "Intro text.\n\nSee this and that page.\n\nOnly two")
        let prose = (0..<6).map { #"<a href="/x/\#($0)">word</a> and many other plain words around it, so it reads as text"# }.joined(separator: " ")
        #expect(HTMLText.article("<p>\(prose)</p>").text.contains("many other plain words"))
    }

    @Test func unclosedOrStrayTagsNeverEatThePage() {
        #expect(HTMLText.article("<nav><a href=\"/\">Home</a><p>Body stays.</p>").text.contains("Body stays."))
        #expect(HTMLText.article("</nav></div><p>Body stays.</p>").text == "Body stays.")
        #expect(HTMLText.article("<ul><li>a<li>b</ul><nav><ul><li>x<li>y</ul></nav><p>after</p>").text == "- a\n- b\n\nafter")
    }

    @Test func aHugeNavHeavyPageIsReadInLinearTime() {
        let huge = String(repeating: "<nav><ul><li><a href=\"/x\">Menu</a></li></ul></nav><div><p>Some <b>text</b> here.</p>", count: 20_000)
        let start = ContinuousClock.now
        let text = HTMLText.article(huge).text
        #expect(text.hasPrefix("Some text here.") && !text.contains("Menu"))
        #expect(ContinuousClock.now - start < .seconds(10))
        let deep = String(repeating: "<div>", count: 50_000) + "deep" + String(repeating: "</span>", count: 50_000)
        #expect(HTMLText.article(deep).text == "deep")
    }
}

struct ProsePagingTests {
    @Test func windowsEndAfterASentenceAndReassembleExactly() {
        let original = (0..<400).map { "Sentence number \($0) says something plain." }.joined(separator: " ")
        var rebuilt = "", offset: Int? = 0, pages = 0
        while let current = offset {
            let page = Page.prose(original, offset: current, limit: 500)
            pages += 1
            if let hint = page.range(of: "\n[more available: ") {
                let window = String(page[..<hint.lowerBound])
                #expect(window.hasSuffix("plain."), "\(window.suffix(30))")
                rebuilt += window
                offset = Int(page.components(separatedBy: "offset=").last!.dropLast())
            } else { rebuilt += page; offset = nil }
        }
        #expect(rebuilt == original && pages > 10)
    }

    @Test func aParagraphOrLineBreakIsABoundaryAndAWordIsNeverSplit() {
        let lines = (0..<200).map { "line \($0) without any full stop" }.joined(separator: "\n")
        let line = Page.prose(lines, offset: nil, limit: 300)
        #expect(line.components(separatedBy: "\n[more").first?.hasSuffix("stop") == true)
        let words = Array(repeating: "alphabet", count: 2000).joined(separator: " ")
        var offset = 0
        for _ in 0..<5 {
            let page = Page.prose(words, offset: offset, limit: 1000)
            let window = String(page[..<page.range(of: "\n[more")!.lowerBound])
            #expect(window.split(separator: " ").allSatisfy { $0 == "alphabet" })
            offset += window.count
        }
    }

    @Test func aWindowWithNoBoundaryInItsLastPartIsCutWhereItIsFullAndShortTextIsWhole() {
        let solid = String(repeating: "x", count: 2000)
        #expect(Page.prose(solid, offset: nil, limit: 500).hasPrefix(String(repeating: "x", count: 500) + "\n[more available: 1500 characters left. Call again with offset=500]"))
        #expect(Page.prose("Short. Text.", offset: nil, limit: 500) == "Short. Text." && Page.prose("", offset: nil) == "(empty)")
        let cjk = String(repeating: "这是一个句子。", count: 300)
        #expect(Page.prose(cjk, offset: nil, limit: 100).components(separatedBy: "\n[more").first?.hasSuffix("。") == true)
    }
}

@MainActor
struct WebFetchArticleTests {
    @Test func aFetchedNavHeavyPageStartsWithTheLeadAndPagesOnSentences() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(navHeavyPage(sentences: 80))
        let tool = h.webTool
        let first = try await tool.call(arguments: .init(action: .fetch, url: "https://en.wikipedia.org/wiki/Eiffel_Tower"))
        #expect(first.hasPrefix("Eiffel Tower - Wikipedia\nhttps://en.wikipedia.org/wiki/Eiffel_Tower\n\nThe Eiffel Tower is a wrought-iron lattice tower"))
        #expect(!first.contains("Menu entry") && !first.contains("Language 1"))
        let window = try #require(first.components(separatedBy: "\n[more available").first)
        #expect(window.hasSuffix("follows.") || window.hasSuffix("1889 World's Fair."), "\(window.suffix(40))")
        let offset = try #require(Int(first.components(separatedBy: "offset=").last?.dropLast() ?? ""))
        let next = try await tool.call(arguments: .init(action: .fetch, url: "https://en.wikipedia.org/wiki/Eiffel_Tower", offset: offset))
        #expect(next.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("The Eiffel Tower") || next.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Part"))
        #expect(h.fetcher.urls.count == 1)
    }

    @Test func theLinkListStaysAtTheEndWithItsCapsEvenWhenMenusAreDropped() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(navHeavyPage())
        let page = try await h.webTool.call(arguments: .init(action: .fetch, url: "https://en.wikipedia.org/wiki/Eiffel_Tower"))
        let rows = page.components(separatedBy: "\nLinks (exact addresses):\n")
        #expect(rows.count == 2 && rows[1].split(separator: "\n").count <= WebTool.maxLinks && rows[1].count <= WebTool.linkCharacters + 60)
        #expect(page.hasSuffix(String(rows[1])) && rows[1].contains("-> https://en.wikipedia.org/wiki/Menu_0"))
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
        #expect(result.hasPrefix("Swift & Actors \u{2014} Notes\nhttps://example.com/post\n\nConcurrency"))
        #expect(h.presenter.asked.isEmpty && h.fetcher.urls.map(\.absoluteString) == ["https://example.com/post"])
        _ = try await h.webTool.call(arguments: .init(action: .fetch, url: "example.org"))
        #expect(h.fetcher.urls.last?.absoluteString == "https://example.org")
    }

    @Test func fetchedPagesListTheirExactLinksSoNoAddressIsInvented() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve(articleHTML)
        let article = try await h.webTool.call(arguments: .init(action: .fetch, url: "https://example.com/post"))
        #expect(article.contains("\nLinks (exact addresses):\n- Home -> https://example.com/\n- About -> https://example.com/about\n- link -> https://x.test?a=1&b=2"))
        h.fetcher.serve(##"<p>1. Speedping</p><a href="item?id=48123456">45 comments</a> <a href="#top">Top</a> <a href="mailto:a@b.c">Mail</a> <a href="https://news.test/item?id=48123456">again</a><a href="/img"><img src="x.png"></a>"##)
        let front = try await h.webTool.call(arguments: .init(action: .fetch, url: "https://news.test/"))
        #expect(front.hasSuffix("Links (exact addresses):\n- 45 comments -> https://news.test/item?id=48123456"))
        h.fetcher.serve("<p>none</p>")
        #expect(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://news.test/none")) == "https://news.test/none\n\nnone")
        h.fetcher.serve(#"{"a": "<a href='/x'>x</a>"}"#, contentType: "application/json")
        #expect(!(try await h.webTool.call(arguments: .init(action: .fetch, url: "https://api.test/j"))).contains("Links"))
    }

    @Test func theLinkListIsBoundedByCountAndCharactersAndNeverShortensAnAddress() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.fetcher.serve((0..<60).map { #"<a href="/page/\#($0)">Link number \#($0)</a>"# }.joined())
        let many = try await h.webTool.call(arguments: .init(action: .fetch, url: "https://example.com/list"))
        let rows = many.split(separator: "\n").filter { $0.hasPrefix("- ") }
        #expect(rows.count == WebTool.maxLinks && rows.last == "- Link number 39 -> https://example.com/page/39")
        let cut = WebTool.linkList((0..<40).map { (text: "t\($0)", url: "https://example.com/" + String(repeating: "a", count: 200) + "\($0)") })
        let kept = cut.split(separator: "\n").filter { $0.hasPrefix("- ") }
        #expect(!kept.isEmpty && kept.count < 40 && cut.count <= WebTool.linkCharacters + 60 && kept.allSatisfy { $0.contains(String(repeating: "a", count: 200)) })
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
        #expect(try await h.webTool.call(arguments: .init(action: .search, query: "x")).hasSuffix("failed: No internet connection."))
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
