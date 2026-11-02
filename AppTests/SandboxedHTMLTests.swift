@testable import Rick
import WebKit
import XCTest

@MainActor
final class SandboxedHTMLTests: XCTestCase {
    private final class Action: WKNavigationAction {
        let url: String, kind: WKNavigationType
        init(_ url: String, _ kind: WKNavigationType) { self.url = url; self.kind = kind; super.init() }
        override var request: URLRequest { URLRequest(url: URL(string: url)!) }
        override var navigationType: WKNavigationType { kind }
    }

    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    }

    func testThePolicyComesBeforeTheModelsMarkupAndForbidsEverythingButStylesAndInlineImages() {
        let page = SandboxedHTML.page("<p>hi</p>")
        let policy = try! XCTUnwrap(page.range(of: "Content-Security-Policy")), body = try! XCTUnwrap(page.range(of: "<p>hi</p>"))
        XCTAssertLessThan(policy.lowerBound, body.lowerBound)
        for rule in ["default-src 'none'", "img-src data:", "form-action 'none'", "base-uri 'none'"] { XCTAssertTrue(SandboxedHTML.policy.contains(rule), rule) }
        XCTAssertFalse(SandboxedHTML.policy.contains("script-src") || SandboxedHTML.policy.contains("connect-src"))
    }

    func testOnlyTheCardsOwnLoadIsAllowedAndScriptStaysOffForEveryNavigation() async {
        let delegate = SandboxedHTML.Coordinator()
        let view = SandboxedHTML.makeWebView(delegate: delegate)
        for (url, kind, allowed) in [("about:blank", WKNavigationType.other, true), ("https://example.com/", .linkActivated, false), ("https://example.com/", .other, false),
                                     ("file:///etc/passwd", .other, false), ("about:blank", .formSubmitted, false)] {
            let (policy, preferences) = await delegate.webView(view, decidePolicyFor: Action(url, kind), preferences: WKWebpagePreferences())
            XCTAssertEqual(policy == .allow, allowed, "\(url) \(kind.rawValue)")
            XCTAssertFalse(preferences.allowsContentJavaScript)
        }
    }

    func testAScriptInTheMarkupDoesNotRunAndNothingIsStored() async throws {
        let delegate = SandboxedHTML.Coordinator(), loaded = Loaded()
        let view = SandboxedHTML.makeWebView(delegate: delegate)
        view.navigationDelegate = loaded
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(view.configuration.userContentController.userScripts.isEmpty)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            loaded.done = continuation
            view.loadHTMLString(SandboxedHTML.page("<title>plain</title><script>document.title='script ran'</script><p id=p>hi</p>"), baseURL: nil)
        }
        let title = try await view.evaluateJavaScript("document.title") as? String
        let text = try await view.evaluateJavaScript("document.getElementById('p').innerText") as? String
        XCTAssertEqual(title, "plain")
        XCTAssertEqual(text, "hi")
    }
}
