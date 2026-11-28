import Foundation
import Observation
import RBrowser

/// The phone's one browser, alive as long as the app. `browse` drives it, the browser sheet shows it, and it holds still while the app is in the background, where iOS freezes web pages.
@MainActor @Observable
public final class PhoneBrowser {
    public let browser: WebKitBrowser
    /// Whether Rick has a page open: what a "Rick is browsing" chip shows on.
    public var isOpen: Bool { browser.presence.tabCount > 0 }
    /// Whether the page needs the user's own hands (sign-in, payment, passkey). The browser is already held when this is true.
    public var needsYou: Bool { browser.presence.handoff != nil }

    public init(options: WebKitOptions = WebKitOptions()) {
        browser = WebKitBrowser(options: options, judge: { NavigationJudge.judge })
    }

    /// Runs when a page starts needing the user, so the host can bring the browser up.
    public func onNeedsYou(_ show: @escaping @MainActor () -> Void) {
        browser.onHandoff = { _ in show() }
    }

    /// Call with the app's foreground state. Going to the background holds the browser, unless the user already holds it; coming back releases only what the background held.
    public func appIsActive(_ active: Bool) {
        let presence = browser.presence
        if active {
            if presence.pausedBy == .background { browser.resume() }
        } else if !presence.isPaused {
            browser.pause(for: .background)
        }
    }
}
