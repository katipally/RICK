import AppKit
import RBrowser
import RHome
import RTools
import SwiftUI

/// The window where the person watches Rick browse, takes the page over to sign in or pay, and hands it back. One window, kept while it is open.
@MainActor
final class BrowserWindow: NSObject, NSWindowDelegate {
    static let shared = BrowserWindow()
    private static let minimumContent = NSSize(width: 480, height: 360)
    private var window: NSWindow?
    private var host: NSHostingController<WatchHost>?
    private var browser: WebKitBrowser?
    /// The person's own Safari, offered as "Use my Safari" while `isOn` (the setting) says so. Set once at launch.
    var safari: (connector: SafariConnector, isOn: @MainActor () -> Bool)?

    /// `request` is the chat message that browsed, shown as "From chat" when the chat's browser card opens the window; other ways in keep what the window shows.
    func show(_ browser: WebKitBrowser, from request: String? = nil) {
        NSApp.activate()
        let root = WatchHost(browser: browser, safari: safari, request: request) { [weak self] in self?.close() }
        if let window {
            if request != nil { host?.rootView = root }
            return window.makeKeyAndOrderFront(nil)
        }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = String(localized: "Rick's browser")
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContent
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? Self.minimumContent
        window.setContentSize(NSSize(width: min(max(screen.width * 0.5, Self.minimumContent.width), screen.width * 0.9), height: min(max(screen.height * 0.75, Self.minimumContent.height), screen.height * 0.9)))
        window.center()
        window.setFrameAutosaveName("RickBrowser")
        window.delegate = self
        self.window = window
        self.host = host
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
        host = nil
        browser?.giveBack()
        browser = nil
    }
}

/// The watch view, with "Use my Safari" while that setting is on. The setting is read in `body`, so the button follows the switch.
private struct WatchHost: View {
    let browser: WebKitBrowser
    let safari: (connector: SafariConnector, isOn: @MainActor () -> Bool)?
    let request: String?
    let close: @MainActor () -> Void

    var body: some View {
        BrowserWatchView(browser: browser, origin: request.map { (title: String(localized: "From chat: \($0)"), symbol: "bubble.left") },
                         useMySafari: safari?.isOn() == true ? useMySafari : nil, onClose: close)
    }

    /// The person's own press, so it may raise the macOS Automation prompt itself. The page opens in a new tab Rick then tracks, brought forward with Safari.
    private func useMySafari(_ url: URL) {
        guard let connector = safari?.connector else { return }
        Task {
            if !AutomationConsent.isGranted(SafariConnector.bundleID), !(await AutomationConsent.grant(SafariConnector.bundleID)) {
                NSWorkspace.shared.open(AutomationConsent.settingsURL)
                return
            }
            do { _ = try await connector.open(url, show: true) } catch { RickLog.error("Use my Safari: \(error.localizedDescription)") }
            NSRunningApplication.runningApplications(withBundleIdentifier: SafariConnector.bundleID).first?.activate()
        }
    }
}
