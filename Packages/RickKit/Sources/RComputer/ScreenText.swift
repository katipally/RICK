import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// What one app's focused window shows, read through accessibility.
public struct ScreenText: Sendable, Equatable {
    public var appName: String
    public var bundleID: String
    /// Nil when the app has no focused or main window.
    public var windowTitle: String?
    /// The http or https address of the page in a browser window. Nil when there is none or it could not be read.
    public var url: String?
    public var text: String
    /// Whether the walk stopped at its node or time limit before it saw the whole window.
    public var truncated: Bool
    /// Whether this is a System Settings pane that grants control of the Mac, or one that could not be identified.
    public var sensitivePane: Bool

    public init(appName: String, bundleID: String, windowTitle: String? = nil, url: String? = nil, text: String = "", truncated: Bool = false, sensitivePane: Bool = false) {
        self.appName = appName; self.bundleID = bundleID; self.windowTitle = windowTitle; self.url = url
        self.text = text; self.truncated = truncated; self.sensitivePane = sensitivePane
    }
}

public enum ScreenTextReader {
    /// Most characters one window contributes, so a huge document cannot flood the index.
    static let maxCharacters = 200_000
    private static let valued: Set<String> = [kAXStaticTextRole, kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    private static let labeled: Set<String> = [kAXButtonRole, kAXMenuItemRole, kAXMenuButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, "AXLink"]

    /// The focused window of the app with `pid`, as text. Values are whole, secure and password-like fields are skipped, and the walk is
    /// bounded by `maxNodes` and `seconds` of AX calls. Nil without the Accessibility grant, for a gone app, or when the read overruns
    /// its limit because the app is stuck. O(nodes walked).
    public static func read(pid: pid_t, maxNodes: Int = 8000, seconds: Double = 1.5) async -> ScreenText? {
        guard AXIsProcessTrusted(), let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let name = app.localizedName ?? "", bundleID = app.bundleIdentifier ?? ""
        return try? await bounded(seconds + 1.5) {
            let backend = SystemComputerBackend()
            // The page tree of a Chromium browser only exists once it was asked for.
            if SystemComputerBackend.isChromium(pid: pid) { _ = backend.awaken(pid: pid, waiting: 1) }
            var budget = WalkBudget(seconds: seconds, maxNodes: maxNodes)
            var result = read(root: backend.fullTextRoot(pid: pid), name: name, bundleID: bundleID, budget: &budget)
            if SensitiveAppList.isSettings(bundleID) {
                let sidebar = SettingsPane.selectedSidebarIDs(in: AXComputerElement(element: AXUIElementCreateApplication(pid)))
                result.sensitivePane = sidebar.isEmpty || SensitiveAppList().coversPane(bundleID: bundleID, title: result.windowTitle ?? "", sidebarIDs: sidebar)
            }
            return result
        }
    }

    /// Every line Vision reads in `image`, newline joined, one page at a time. Empty when nothing is read.
    public static func ocr(_ image: CGImage) async -> String { await DesktopOCR.pageText(image) }

    static func read(root: any UIElementRef, name: String, bundleID: String, budget: inout WalkBudget) -> ScreenText {
        var result = ScreenText(appName: name, bundleID: bundleID)
        guard let window = root.related(kAXFocusedWindowAttribute) ?? root.related(kAXMainWindowAttribute) else { return result }
        result.windowTitle = window.node().title
        var lines: [String] = [], length = 0
        ElementSearch.walk(window, budget: &budget) { element, _, node in
            if result.url == nil, node.role == "AXWebArea" { result.url = webURL(element.attribute(kAXURLAttribute)) }
            guard length < maxCharacters, !node.isSecure, !ComputerSafety.isPasswordLike(node), let line = line(of: node), lines.last != line else { return }
            lines.append(String(line.prefix(maxCharacters - length)))
            length += line.count + 1
        }
        result.url = result.url ?? webURL(window.attribute(kAXDocumentAttribute))
        result.text = lines.joined(separator: "\n")
        result.truncated = budget.exhausted
        return result
    }

    /// Text-bearing elements show their value; controls show their label. Containers show nothing, since their children say it.
    private static func line(of node: UINode) -> String? {
        let text = valued.contains(node.role) ? node.value : labeled.contains(node.role) ? (node.title.isEmpty ? node.desc : node.title) : ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `raw` when it is an http or https address with a host; file, about and extension pages are not pages to remember.
    static func webURL(_ raw: String?) -> String? {
        guard let raw, let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url.absoluteString
    }
}
