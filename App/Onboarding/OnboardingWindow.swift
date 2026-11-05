import AppKit
import RHome
import SwiftUI

/// The setup window. Rick has no Dock icon, so it takes one while this window is open and gives it back when it closes.
/// Closing it by any route counts as finished, so it never opens again by itself.
@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindow()
    private static let minimumContent = NSSize(width: 460, height: 420)
    private var window: NSWindow?
    private var core: RickCore?
    private var chat: ChatStore?
    private var openRick: () -> Void = {}
    /// A `show()` before `attach` waits here, since the menu is live while Rick is still starting.
    private var showWhenAttached = false

    func attach(core: RickCore, chat: ChatStore, openRick: @escaping () -> Void) {
        self.core = core; self.chat = chat; self.openRick = openRick
        if showWhenAttached { showWhenAttached = false; show() }
    }

    func show() {
        guard let core, let chat else { showWhenAttached = true; return }
        let window = window ?? makeWindow(core: core, chat: chat)
        self.window = window
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(core: RickCore, chat: ChatStore) -> NSWindow {
        let host = NSHostingController(rootView: OnboardingView(core: core, chat: chat, openRick: openRick, close: { [weak self] in self?.window?.close() }))
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = String(localized: "Set Up Rick")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContent
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? Self.minimumContent
        window.setContentSize(NSSize(width: min(max(screen.width * 0.4, Self.minimumContent.width), screen.width * 0.9), height: min(max(screen.height * 0.7, Self.minimumContent.height), screen.height * 0.9)))
        window.center()
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        if let core, !core.onboardingCompleted {
            do { try core.completeOnboarding() } catch { RickLog.error("Could not save that setup is finished: \(error.localizedDescription)") }
        }
        NSApp.setActivationPolicy(.accessory)
        // Cleared now so a show() right after the close builds a fresh window. The hosting view is still on screen while the window closes, so the old one is released after.
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        Task { withExtendedLifetime(closing) {} }
    }
}
