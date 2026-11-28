import Observation
import RDesign
import SwiftUI
import WebKit

/// What a person sees while Rick browses: the page itself, where Rick last pointed, who holds the page, and what the page needs from them.
/// The page ignores touches and clicks until the person takes over, so a stray tap cannot fight the agent. Sizes follow the container; the web view is resized with it.
public struct BrowserWatchView: View {
    private let browser: WebKitBrowser
    private let onClose: @MainActor () -> Void
    @State private var facts = PageFacts()

    /// `onClose` runs after the browsing session has ended, so the host can dismiss itself.
    public init(browser: WebKitBrowser, onClose: @escaping @MainActor () -> Void) {
        self.browser = browser
        self.onClose = onClose
    }

    public var body: some View {
        let presence = browser.presence
        VStack(spacing: 0) {
            bar(presence)
            if let kind = presence.handoff { banner(kind) }
            page(presence)
        }
        .background(Color.rickSolid)
        .task(id: presence.webView.map { ObjectIdentifier($0) }) { facts.follow(presence.webView) }
    }

    private func bar(_ presence: WebKitPresence) -> some View {
        HStack(spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(facts.title.isEmpty ? "Rick's browser" : facts.title).font(.rickCaptionMedium).lineLimit(1)
                if !facts.url.isEmpty { Text(facts.url).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.middle) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if presence.tabCount > 1 {
                Label("\(presence.tabCount)", systemImage: "square.on.square").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                    .accessibilityLabel("\(presence.tabCount) tabs")
            }
            Button(presence.isPaused ? "Give back" : "Take over") { if presence.isPaused { browser.resume() } else { browser.pause() } }
                .buttonStyle(.rick(presence.isPaused ? .primary : .secondary, size: .compact))
            RickCloseButton(Text("Close")) {
                Task { await browser.close(); onClose() }
            }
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
            } else {
                RickEmptyState(symbol: "globe", title: "Nothing open", message: "Rick has not opened a page yet.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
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

/// The current page's title and address, followed from the web view because WebKit reports them only through key-value observing.
@MainActor @Observable
private final class PageFacts {
    var title = ""
    var url = ""
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []

    func follow(_ web: WKWebView?) {
        observers = []
        read(web)
        guard let web else { return }
        observers = [
            web.observe(\.title) { [weak self] web, _ in MainActor.assumeIsolated { self?.read(web) } },
            web.observe(\.url) { [weak self] web, _ in MainActor.assumeIsolated { self?.read(web) } }
        ]
    }

    private func read(_ web: WKWebView?) {
        title = web?.title ?? ""
        url = web?.url.map { BrowserURL.display($0.absoluteString) } ?? ""
    }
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
