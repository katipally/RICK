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

    private static func record(_ entry: [String: Any], rank: Int) -> WindowRecord? {
        guard let id = entry[kCGWindowNumber as String] as? Int, let pid = entry[kCGWindowOwnerPID as String] as? Int else { return nil }
        let bounds = (entry[kCGWindowBounds as String] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } ?? .zero
        return WindowRecord(windowID: id, pid: pid_t(pid), appName: entry[kCGWindowOwnerName as String] as? String ?? "",
                            title: entry[kCGWindowName as String] as? String ?? "", bounds: bounds,
                            layer: entry[kCGWindowLayer as String] as? Int ?? 0, zIndex: rank,
                            isOnScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false, alpha: entry[kCGWindowAlpha as String] as? Double ?? 1)
    }
}
