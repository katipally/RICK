import SwiftUI
import WebKit

/// Level 4 of a card: free-form HTML the model wrote, shown with nothing to reach.
/// No script runs (the page's own and any it injects), nothing loads from the network or disk, no link or form leaves the page,
/// no popup opens, and nothing is stored. The page has no handle back into Rick: no script message handler is registered.
#if os(macOS)
private typealias PlatformWebRepresentable = NSViewRepresentable
#else
private typealias PlatformWebRepresentable = UIViewRepresentable
#endif

struct SandboxedHTML: PlatformWebRepresentable {
    let html: String

    /// Content policy for the page itself, written before the model's markup so it cannot be removed. Inline styles and `data:` images are the only things allowed.
    static let policy = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'"

    /// The system colors follow light and dark without a hardcoded palette, and the page wraps to the width it is given.
    static func page(_ body: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(policy)">
        <meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="light dark">
        <style>html{color-scheme:light dark;background:Canvas;color:CanvasText;font:-apple-system-body;overflow-wrap:anywhere}body{margin:0}img,svg,table{max-width:100%}</style>
        \(body)
        """
    }

    /// One in-memory store for every card: each `nonPersistent()` call starts its own network session, and no card keeps anything.
    private static let dataStore = WKWebsiteDataStore.nonPersistent()

    static func makeWebView(delegate: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = delegate
        view.uiDelegate = delegate
        view.allowsLinkPreview = false
        #if os(macOS)
        view.allowsMagnification = false
        #endif
        return view
    }

    private func update(_ view: WKWebView, _ coordinator: Coordinator) {
        guard coordinator.loaded != html else { return }
        coordinator.loaded = html
        view.loadHTMLString(Self.page(html), baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { Self.makeWebView(delegate: context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) { update(view, context.coordinator) }
    #else
    func makeUIView(context: Context) -> WKWebView { Self.makeWebView(delegate: context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, context.coordinator) }
    #endif

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loaded: String?

        /// Only the load of the card's own markup goes ahead. Links, redirects, refreshes, frames and form posts are all refused.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            preferences.allowsContentJavaScript = false
            let own = action.navigationType == .other && action.targetFrame?.isMainFrame != false && action.request.url?.absoluteString == "about:blank"
            return (own ? .allow : .cancel, preferences)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    }
}
