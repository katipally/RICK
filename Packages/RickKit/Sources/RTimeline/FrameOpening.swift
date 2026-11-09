import Foundation

/// How a frame is opened again: in the app it was captured in. A browser takes the page's address; any other app is brought forward, because a frame
/// records an app, a window title and a web address, never a document path.
public enum FrameOpening {
    public enum Action: Sendable, Equatable {
        /// The page in the browser it was seen in.
        case page(URL, bundleID: String)
        case launch(bundleID: String)
        /// The app is no longer installed, so the page opens in the default browser.
        case defaultBrowser(URL)
        /// The app is gone and there is no page to open instead.
        case unavailable
    }

    /// `isInstalled` answers whether an app with that bundle id is on this Mac.
    public static func action(bundleID: String, url: String?, isInstalled: (String) -> Bool) -> Action {
        let page = url.flatMap(web)
        guard !bundleID.isEmpty, isInstalled(bundleID) else { return page.map(Action.defaultBrowser) ?? .unavailable }
        if PrivacyGate.isBrowser(bundleID), let page { return .page(page, bundleID: bundleID) }
        return .launch(bundleID: bundleID)
    }

    /// `raw` when it is an http or https address with a host; the capture only keeps those, but a row may be older than that rule.
    static func web(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }
}
