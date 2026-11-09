import AppKit
import Observation
import RTimeline
import SwiftUI

/// The pictures that say where a moment happened: an app's icon from the system, kept per bundle id, and a site's icon from the timeline's own cache.
/// A site icon is asked for only once something on screen needs it, so a day of browsing never fetches a hundred sites at once.
@MainActor @Observable
final class TimelineIcons {
    /// A site to label: the host and the app and window it was seen in, which decide whether it may be asked for.
    struct SiteRequest: Hashable {
        let host: String
        let bundleID: String
        let appName: String
        let windowTitle: String

        init(host: String, bundleID: String, appName: String, windowTitle: String) {
            self.host = host
            self.bundleID = bundleID
            self.appName = appName
            self.windowTitle = windowTitle
        }

        /// Nil unless the frame was a page in a browser.
        init?(bundleID: String, appName: String, windowTitle: String, url: String?) {
            guard let host = FaviconPolicy.siteHost(bundleID: bundleID, url: url) else { return nil }
            self.init(host: host, bundleID: bundleID, appName: appName, windowTitle: windowTitle)
        }

        init?(_ span: TimelineSpan) {
            guard let host = span.host else { return nil }
            self.init(host: host, bundleID: span.bundleID, appName: span.appName, windowTitle: span.windowTitle)
        }
    }

    private let favicons: FaviconStore
    private let policy: @MainActor () -> FaviconPolicy
    private var loaded: [String: NSImage] = [:]
    @ObservationIgnored private var apps: [String: NSImage] = [:]
    @ObservationIgnored private var asked = Set<String>()

    init(favicons: FaviconStore, policy: @escaping @MainActor () -> FaviconPolicy) {
        self.favicons = favicons
        self.policy = policy
    }

    /// The icon of the installed app, or the system's generic app icon for one that is gone or unknown. Found once per bundle id.
    func app(_ bundleID: String) -> NSImage {
        if let found = apps[bundleID] { return found }
        let workspace = NSWorkspace.shared
        let icon = workspace.urlForApplication(withBundleIdentifier: bundleID).map { workspace.icon(forFile: $0.path) } ?? workspace.icon(for: .application)
        apps[bundleID] = icon
        return icon
    }

    /// The site icons held so far; empty while the setting is off, so turning it off shows the app icons at once.
    var sites: [String: NSImage] { policy().enabled ? loaded : [:] }

    /// Starts getting the icon of each site not held yet, once each. A site that is not allowed, offline or without an icon stays on the app icon.
    func want(_ requests: some Sequence<SiteRequest>) {
        let policy = policy()
        for request in requests where loaded[request.host] == nil && !asked.contains(request.host) && policy.allows(bundleID: request.bundleID, appName: request.appName, windowTitle: request.windowTitle) {
            asked.insert(request.host)
            Task { await load(request.host) }
        }
    }

    private func load(_ host: String) async {
        let file = await favicons.icon(for: host, fetching: true)
        let data = await Task.detached { file.flatMap { try? Data(contentsOf: $0) } }.value
        if let image = data.flatMap(NSImage.init(data:)) { loaded[host] = image } else { asked.remove(host) }
    }
}

extension NSImage {
    /// A copy that draws `side` points square, for a menu item or a small label.
    func sized(_ side: CGFloat) -> NSImage {
        let copy = self.copy() as? NSImage ?? self
        copy.size = NSSize(width: side, height: side)
        return copy
    }
}

/// Where a moment happened, as one picture: the site's icon with the app's as a badge when the site has one, else the app's icon, over a wash of the app's color.
struct SourceIcon: View {
    let icons: TimelineIcons
    let bundleID: String
    var site: TimelineIcons.SiteRequest?
    var size = RickSize.rowMark

    var body: some View {
        let siteIcon = site.flatMap { icons.sites[$0.host] }
        ZStack(alignment: .bottomTrailing) {
            if let siteIcon {
                Image(nsImage: siteIcon).resizable().scaledToFit().clipShape(.rect(cornerRadius: size / 5)).padding(size / 10)
                Image(nsImage: icons.app(bundleID)).resizable().scaledToFit().frame(width: size / 2, height: size / 2)
            } else {
                Image(nsImage: icons.app(bundleID)).resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: site) { if let site { icons.want([site]) } }
    }
}
