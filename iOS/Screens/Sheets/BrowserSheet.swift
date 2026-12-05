import RBrowser
import RDesign
import SwiftUI

/// The page Rick is browsing, large enough to use: the person watches, takes over to sign in or pay, and gives the page back.
struct BrowserSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let browser = app.browser {
                BrowserWatchView(browser: browser.browser, origin: (title: String(localized: "iPhone browser"), symbol: "iphone")) { dismiss() }
            } else {
                RickEmptyState(symbol: "globe", title: "Nothing open")
            }
        }
        .background(Color.rickSolid)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(app.browser?.browser.presence.pausedBy == .user)
    }
}
