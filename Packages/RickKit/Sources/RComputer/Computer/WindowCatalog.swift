import ApplicationServices
import CoreGraphics
import Foundation
import RChat

struct WindowRecord: Sendable, Equatable {
    var windowID: Int
    var pid: pid_t
    var appName: String
    var title: String
    var bounds: CGRect
    var layer: Int
    /// Larger is nearer the front; WindowServer lists windows front to back.
    var zIndex: Int
    var isOnScreen: Bool
    var alpha: Double = 1
    /// Whether the app reports this window minimized, as `WindowCatalog.reachable` read it. An on-screen window is not.
    var minimized = false
    /// The window's `AXSubrole` (AXStandardWindow for a document or browser window, another for a utility, system or floating one), and whether it is the app's `AXMain` and `AXFocused`
    /// window, as `WindowCatalog.reachable` read them with `describing`. Empty and false when not read.
    var subrole = ""
    var isMainWindow = false
    var isFocused = false
    /// The Spaces this window is on and the Space the user is on, as `WindowCatalog.withSpaces` read them. Nil when not read or not available.
    var spaceIDs: [Int]?
    var currentSpaceID: Int?

    var onCurrentSpace: Bool? { spaceIDs.flatMap { ids in currentSpaceID.map { ids.contains($0) } } }

    /// The shape `list_windows` and `launch_app` return. The Space fields are null when they were not read.
    var json: JSONValue {
        .object(["window_id": .int(windowID), "pid": .int(Int(pid)), "app_name": .string(appName), "title": .string(title), "bounds": .rect(bounds),
                 "layer": .int(layer), "z_index": .int(zIndex), "is_on_screen": .bool(isOnScreen), "minimized": .bool(minimized),
                 "subrole": .string(subrole), "is_main": .bool(isMainWindow), "is_focused": .bool(isFocused),
                 "current_space_id": currentSpaceID.map { .int($0) } ?? .null, "on_current_space": onCurrentSpace.map { .bool($0) } ?? .null,
                 "space_ids": spaceIDs.map { .array($0.map { .int($0) }) } ?? .null])
    }
}

/// Who owns a CGWindowID, as seen by a caller that asked about one pid. A sandboxed app's Open and Save panel belongs to a panel service.
enum WindowOwner: Sendable, Equatable {
    case samePid
    case unknown
    case foreign(pid: pid_t, appName: String)
}

enum WindowCatalog {
    /// Floating panels (the Fonts panel, inspectors), utility windows and modal panels sit between the normal level and the Dock's (20).
    static let panelLayers = 1...19

    /// One WindowServer read, O(windows). Without Screen Recording the system hides other apps' titles; the ids and bounds stay.
    /// `desktopElements` keeps the windows below the apps, such as Finder's desktop icons and the wallpaper.
    static func all(onScreenOnly: Bool = false, desktopElements: Bool = false) -> [WindowRecord] {
        var options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly] : [.optionAll]
        if !desktopElements { options.insert(.excludeDesktopElements) }
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return raw.enumerated().compactMap { position, entry in record(entry, rank: raw.count - position) }
    }

    /// `windows` with the Spaces each is on and the current Space. One WindowServer call per window, O(windows). Unchanged where the private calls are missing.
    static func withSpaces(_ windows: [WindowRecord], symbols: SkyLightSymbols = .system) -> [WindowRecord] {
        guard let current = symbols.currentSpaceID else { return windows }
        return windows.map { window in
            var read = window
            read.currentSpaceID = current
            read.spaceIDs = symbols.spaceIDs(of: window.windowID)
            return read
        }
    }

    static func window(id: Int) -> WindowRecord? { all().first { $0.windowID == id } }

    static func owner(of windowID: Int, pid: pid_t, in windows: [WindowRecord]) -> WindowOwner {
        guard let window = windows.first(where: { $0.windowID == windowID }) else { return .unknown }
        return window.pid == pid ? .samePid : .foreign(pid: window.pid, appName: window.appName)
    }

    static func owner(of windowID: Int, pid: pid_t) -> WindowOwner { owner(of: windowID, pid: pid, in: all()) }

    /// `app` names an app by exact bundle ID or by part of its name, in any case.
    static func matches(_ filter: String, appName: String, bundleID: String?) -> Bool {
        let wanted = filter.folded
        return !wanted.isEmpty && (bundleID?.folded == wanted || appName.folded.contains(wanted))
    }

    /// Drops the helper windows AppKit keeps off screen with no title, which no accessibility call can read or move, unless the app's own window list holds them,
    /// and marks the windows that list reports minimized. An app with no window has only helpers, so an empty list drops them too; one whose accessibility is off keeps everything.
    /// `describing` also reads each listed window's subrole and whether it is the app's main and focused window, three accessibility reads per window, for a list of one app.
    /// Runs accessibility calls, so not on the main actor.
    /// A window on another Space that also has no title looks like a helper here; telling them apart needs Space membership, a private API.
    static func reachable(_ windows: [WindowRecord], ax: any ComputerAX, describing: Bool = false) -> [WindowRecord] {
        guard ax.isTrusted else { return windows }
        var listed: [pid_t: [any ComputerElement]] = [:]
        return windows.compactMap { window in
            guard !window.isOnScreen || describing else { return window }
            if listed[window.pid] == nil { listed[window.pid] = ax.application(pid: window.pid).elements(kAXWindowsAttribute) }
            let known = listed[window.pid]?.first { $0.windowID == window.windowID }
            guard window.isOnScreen || known != nil || !window.title.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            var kept = window
            if !window.isOnScreen { kept.minimized = known?.text(kAXMinimizedAttribute) == "1" }
            if describing, let known {
                kept.subrole = known.text(kAXSubroleAttribute) ?? ""
                kept.isMainWindow = known.text(kAXMainAttribute) == "1"
                kept.isFocused = known.text(kAXFocusedAttribute) == "1"
            }
            return kept
        }
    }

    static func summary(_ windows: [WindowRecord]) -> String {
        var lines = ["Found \(windows.count) window(s)."]
        for window in windows {
            let title = window.title.isEmpty ? "(no title)" : "\"\(window.title)\""
            lines.append("- \(window.appName) (pid \(window.pid)) \(title) [window_id: \(window.windowID)]\(window.isOnScreen ? "" : " [off-screen]")")
        }
        return lines.joined(separator: "\n")
    }

    private static func record(_ entry: [String: Any], rank: Int) -> WindowRecord? {
        guard let id = entry[kCGWindowNumber as String] as? Int, let pid = entry[kCGWindowOwnerPID as String] as? Int else { return nil }
        let bounds = (entry[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } ?? .zero
        return WindowRecord(windowID: id, pid: pid_t(pid), appName: entry[kCGWindowOwnerName as String] as? String ?? "",
                            title: entry[kCGWindowName as String] as? String ?? "", bounds: bounds,
                            layer: entry[kCGWindowLayer as String] as? Int ?? 0, zIndex: rank,
                            isOnScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false, alpha: entry[kCGWindowAlpha as String] as? Double ?? 1)
    }
}
