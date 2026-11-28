import AppKit
import RBrowser
import SwiftUI

/// The window where the person watches Rick browse, takes the page over to sign in or pay, and hands it back. One window, kept while it is open.
@MainActor
final class BrowserWindow: NSObject, NSWindowDelegate {
    static let shared = BrowserWindow()
    private static let minimumContent = NSSize(width: 480, height: 360)
    private var window: NSWindow?
    private var browser: WebKitBrowser?

    func show(_ browser: WebKitBrowser) {
        NSApp.activate()
        if let window { return window.makeKeyAndOrderFront(nil) }
        let host = NSHostingController(rootView: BrowserWatchView(browser: browser) { [weak self] in self?.close() })
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = String(localized: "Rick's browser")
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContent
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? Self.minimumContent
        window.setContentSize(NSSize(width: min(max(screen.width * 0.5, Self.minimumContent.width), screen.width * 0.9), height: min(max(screen.height * 0.75, Self.minimumContent.height), screen.height * 0.9)))
        window.center()
        window.delegate = self
        self.window = window
        self.browser = browser
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    /// Closing the window hands a held page back, so the agent is never left waiting on a window nobody sees.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        if browser?.presence.pausedBy == .user { browser?.resume() }
        browser = nil
    }
}
