import AppKit
import RTimeline

/// What opening a frame does and what the button says: the app the frame was captured in, by its bundle id. A page goes to the same browser; a native app is brought
/// forward, since a frame holds no document path. An app that is no longer installed falls back to the default browser, and the label says so.
struct OpenTarget: Equatable {
    let action: FrameOpening.Action
    let title: String
    /// The app whose icon goes on the button; nil when the default browser opens the page.
    let bundleID: String?

    /// Nil when there is nothing to open: the app is gone and there was no page.
    static func make(bundleID: String, appName: String, url: String?, isInstalled: (String) -> Bool = OpenTarget.isInstalled) -> OpenTarget? {
        let action = FrameOpening.action(bundleID: bundleID, url: url, isInstalled: isInstalled)
        let name = appName.isEmpty ? bundleID : appName
        switch action {
        case .page(_, let id), .launch(let id): return OpenTarget(action: action, title: String(localized: "Open in \(name)"), bundleID: id)
        case .defaultBrowser: return OpenTarget(action: action, title: String(localized: "Open in default browser (\(name) is not installed)"), bundleID: nil)
        case .unavailable: return nil
        }
    }

    static func isInstalled(_ bundleID: String) -> Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }

    @MainActor func icon(_ icons: TimelineIcons) -> NSImage {
        if let bundleID { return icons.app(bundleID) }
        guard case .defaultBrowser(let url) = action, let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return NSWorkspace.shared.icon(for: .application) }
        return NSWorkspace.shared.icon(forFile: app.path)
    }

    @MainActor func open() async throws {
        let workspace = NSWorkspace.shared
        switch action {
        case .page(let url, let id):
            if let app = workspace.urlForApplication(withBundleIdentifier: id) {
                _ = try await workspace.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            } else {
                _ = try await workspace.open(url, configuration: NSWorkspace.OpenConfiguration())
            }
        case .launch(let id):
            guard let app = workspace.urlForApplication(withBundleIdentifier: id) else { return }
            _ = try await workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        case .defaultBrowser(let url):
            _ = try await workspace.open(url, configuration: NSWorkspace.OpenConfiguration())
        case .unavailable:
            break
        }
    }
}
