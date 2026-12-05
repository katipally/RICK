import Observation
import RDesign
import SwiftUI
import WebKit

/// What a person sees while Rick browses: the page itself, where Rick last pointed, who holds the page, and what the page needs from them.
/// The page ignores touches and clicks until the person takes over, so a stray tap cannot fight the agent. Sizes follow the container; the web view is resized with it.
public struct BrowserWatchView: View {
    private let browser: WebKitBrowser
    private let onClose: @MainActor () -> Void
    private let useMySafari: (@MainActor (URL) -> Void)?
    private let origin: (title: String, symbol: String)?
    @State private var facts = PageFacts()
    @Environment(\.dynamicTypeSize) private var typeSize

    /// `onClose` runs after the browsing session has ended, so the host can dismiss itself. `useMySafari`, when given, opens the current page in the person's own Safari.
    /// `origin`, when given, is a chip beside the page title: where this browser runs, or the chat that opened it.
    public init(browser: WebKitBrowser, origin: (title: String, symbol: String)? = nil, useMySafari: (@MainActor (URL) -> Void)? = nil, onClose: @escaping @MainActor () -> Void) {
        self.browser = browser
        self.origin = origin
        self.useMySafari = useMySafari
        self.onClose = onClose
    }

    public var body: some View {
        let presence = browser.presence
        VStack(spacing: 0) {
            bar(presence)
            if presence.pausedBy == .user {
                Text("On Give back, Rick takes a fresh look before acting.")
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, RickSpacing.md)
                    .padding(.bottom, RickSpacing.sm)
            }
            if let kind = presence.handoff { banner(kind) }
            page(presence)
            toolbar(presence)
        }
        .background(Color.rickSolid)
        .task(id: presence.webView.map { ObjectIdentifier($0) }) { facts.follow(presence.webView) }
    }

    private func bar(_ presence: WebKitPresence) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RickSpacing.sm)) : AnyLayout(HStackLayout(spacing: RickSpacing.md))
        return layout {
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                HStack(spacing: RickSpacing.sm) {
                    Text(facts.title.isEmpty ? "Rick's browser" : facts.title).font(.rickCaptionMedium).lineLimit(1).layoutPriority(1)
                    if let origin {
                        Label(origin.title, systemImage: origin.symbol)
                            .font(.rickFootnote)
                            .foregroundStyle(Color.rickTextSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, RickSpacing.sm)
                            .padding(.vertical, RickSpacing.hair)
                            .background(Color.rickWell, in: Capsule())
                    }
                }
                if !facts.url.isEmpty {
                    HStack(spacing: RickSpacing.xxs) {
                        if facts.secure { Image(systemName: "lock.fill").accessibilityLabel(Text("Secure connection")) }
                        Text(facts.url).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if presence.tabCount > 1 {
                Label("\(presence.tabCount)", systemImage: "square.on.square").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                    .accessibilityLabel("\(presence.tabCount) tabs")
            }
            if let useMySafari, let url = presence.webView?.url, ["http", "https"].contains(url.scheme) {
                Button("Use my Safari") { useMySafari(url) }
                    .buttonStyle(.rick(.ghost, size: .compact))
                    .help(Text("Open this page in your own Safari, where you are signed in"))
            }
            Button(presence.isPaused ? "Give back" : "Take over") { if presence.isPaused { browser.giveBack() } else { browser.takeOver() } }
                .buttonStyle(.rick(presence.isPaused ? .primary : .secondary, size: .compact))
            Button("End browsing") {
                Task { await browser.close(); onClose() }
            }
            .buttonStyle(.rick(.ghost, size: .compact))
            .accessibilityHint(Text("Closes every page Rick has open"))
        }
        .padding(RickSpacing.md)
    }

    private func banner(_ kind: String) -> some View {
        Label(Self.need(kind), systemImage: RickTone.warning.symbol)
            .font(.rickCaptionMedium)
            .foregroundStyle(RickTone.warning.color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .rickCard(.row)
            .padding(.horizontal, RickSpacing.md)
            .padding(.bottom, RickSpacing.sm)
    }

    private static func need(_ kind: String) -> LocalizedStringKey {
        switch kind {
        case "password": "Rick needs you to sign in"
        case "payment": "Rick needs you to enter payment details"
        case "passkey": "Rick needs you to use your passkey"
        default: "Rick needs you to take over"
        }
    }

    private func page(_ presence: WebKitPresence) -> some View {
        ZStack(alignment: .topLeading) {
            if let web = presence.webView {
                WebHost(web: web).id(ObjectIdentifier(web)).allowsHitTesting(presence.isPaused)
                if !presence.isPaused, let cursor = presence.cursor {
                    Image(systemName: "cursorarrow")
                        .font(.rickIcon)
                        .foregroundStyle(RickInk.blue)
                        .shadow(color: RickInk.halo, radius: RickSpacing.hair)
                        .offset(x: cursor.x, y: cursor.y)
                        .animation(RickMotion.micro, value: cursor)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if let failure = facts.failure { failed(failure, web: web, canRetry: presence.isPaused) }
            } else {
                RickEmptyState(symbol: "globe", title: "Nothing open", message: "Rick has not opened a page yet.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func failed(_ failure: NSError, web: WKWebView, canRetry: Bool) -> some View {
        let offline = [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed].contains(failure.code) && failure.domain == NSURLErrorDomain
        return RickEmptyState(symbol: offline ? "wifi.slash" : "exclamationmark.triangle",
                              title: offline ? "You're offline" : "This page didn't load",
                              message: offline ? "Reconnect to the internet, then try again." : LocalizedStringKey(failure.localizedDescription),
                              actionTitle: canRetry ? "Retry" : nil) {
            facts.clearFailure(web)
            if let url = failure.userInfo[NSURLErrorFailingURLErrorKey] as? URL { web.load(URLRequest(url: url)) } else { web.reload() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.rickSolid)
    }

    /// The person's own controls, live while they hold the page: the agent drives the page through its own calls, and a tap here would fight it.
    private func toolbar(_ presence: WebKitPresence) -> some View {
        let web = presence.webView
        let held = presence.isPaused && web != nil
        return VStack(spacing: 0) {
            ProgressView(value: facts.progress)
                .tint(Color.rickAccent)
                .opacity(facts.isLoading ? 1 : 0)
                .accessibilityHidden(!facts.isLoading)
            HStack(spacing: 0) {
                step("chevron.backward", "Back", enabled: held && facts.canGoBack) { $0.goBack() }
                step("chevron.forward", "Forward", enabled: held && facts.canGoForward) { $0.goForward() }
                if facts.isLoading {
                    step("xmark", "Stop loading", enabled: held) { $0.stopLoading() }
                } else {
                    step("arrow.clockwise", "Reload", enabled: held) { $0.reload() }
                }
            }
        }
        .background(Color.rickSolid)
        .overlay(alignment: .top) { Divider() }
    }

    private func step(_ symbol: String, _ label: LocalizedStringKey, enabled: Bool, _ go: @escaping (WKWebView) -> Void) -> some View {
        Button {
            guard let web = browser.presence.webView else { return }
            facts.clearFailure(web)
            go(web)
        } label: {
            Image(systemName: symbol).font(.rickRowEmphasis).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// Keeps the current page in the window while no watch view shows it, because WebKit throttles a page that is not in one and snapshots it blank.
/// A web view has one superview, so mount this only while `BrowserWatchView` is not on screen.
public struct BrowserKeepAlive: View {
    private let browser: WebKitBrowser

    public init(browser: WebKitBrowser) { self.browser = browser }

    public var body: some View {
        if let web = browser.presence.webView {
            WebHost(web: web).id(ObjectIdentifier(web))
                .frame(width: web.bounds.width, height: web.bounds.height)
                .frame(width: 1, height: 1, alignment: .topLeading)
                .clipped()
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// What the toolbar and the bar show about the current page, followed from the web view because WebKit reports it only through key-value observing.
@MainActor @Observable
private final class PageFacts {
    var title = ""
    var url = ""
    var secure = false
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress = 0.0
    /// The newest load failure of the tab, until another load starts. WebKit has no property for it, so it is read from the tab that is the web view's delegate.
    private(set) var failure: NSError?
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []
    /// The tab's failure when the current load began or was dismissed: a failure only counts when it is not this one.
    @ObservationIgnored private var seen: NSError?

    func follow(_ web: WKWebView?) {
        observers = []
        seen = nil
        read(web)
        guard let web else { return }
        observers = [
            watch(\.title, on: web), watch(\.url, on: web), watch(\.canGoBack, on: web), watch(\.canGoForward, on: web), watch(\.estimatedProgress, on: web),
            // The tab learns of a failure just after loading stops, so read again on the next turn of the main actor.
            web.observe(\.isLoading) { [weak self] web, _ in
                MainActor.assumeIsolated {
                    self?.read(web)
                    Task { @MainActor in self?.read(web) }
                }
            }
        ]
    }

    func clearFailure(_ web: WKWebView?) {
        seen = Self.tab(of: web)?.failure
        failure = nil
    }

    private func watch<Value>(_ key: KeyPath<WKWebView, Value>, on web: WKWebView) -> NSKeyValueObservation {
        web.observe(key) { [weak self] web, _ in MainActor.assumeIsolated { self?.read(web) } }
    }

    private func read(_ web: WKWebView?) {
        title = web?.title ?? ""
        url = web?.url.map { BrowserURL.display($0.absoluteString) } ?? ""
        secure = web?.url?.scheme == "https"
        canGoBack = web?.canGoBack ?? false
        canGoForward = web?.canGoForward ?? false
        progress = web?.estimatedProgress ?? 0
        isLoading = web?.isLoading ?? false
        let latest = Self.tab(of: web)?.failure
        if isLoading { seen = latest }
        failure = isLoading || latest === seen ? nil : latest
    }

    private static func tab(of web: WKWebView?) -> WebKitTab? { web?.navigationDelegate as? WebKitTab }
}

#if canImport(UIKit)
private struct WebHost: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct WebHost: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
