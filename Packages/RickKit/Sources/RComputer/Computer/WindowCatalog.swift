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

    /// The shape `list_windows` and `launch_app` return. Space membership needs a private API, so those fields are null.
    var json: JSONValue {
        .object(["window_id": .int(windowID), "pid": .int(Int(pid)), "app_name": .string(appName), "title": .string(title), "bounds": .rect(bounds),
                 "layer": .int(layer), "z_index": .int(zIndex), "is_on_screen": .bool(isOnScreen),
                 "current_space_id": .null, "on_current_space": .null, "space_ids": .null])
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

    /// Drops the helper windows AppKit keeps off screen with no title, which no accessibility call can read or move, unless the app's own
    /// window list holds them. An app whose list cannot be read keeps everything. Runs accessibility calls, so not on the main actor.
    /// A window on another Space that also has no title looks like a helper here; telling them apart needs Space membership, a private API.
    static func reachable(_ windows: [WindowRecord], ax: any ComputerAX) -> [WindowRecord] {
        guard ax.isTrusted else { return windows }
        var listed: [pid_t: Set<Int>] = [:]
        return windows.filter { window in
            guard !window.isOnScreen, window.title.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
            if listed[window.pid] == nil { listed[window.pid] = Set(ax.application(pid: window.pid).elements("AXWindows").compactMap(\.windowID)) }
            let ids = listed[window.pid] ?? []
            return ids.isEmpty || ids.contains(window.windowID)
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
