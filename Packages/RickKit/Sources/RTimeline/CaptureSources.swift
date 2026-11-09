import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RComputer
import Synchronization

struct AppRef: Sendable, Equatable {
    var pid: pid_t
    var name: String
    var bundleID: String
}

/// The app in front as the activation notifications last reported it, so a tick reads memory instead of asking LaunchServices.
enum FrontApp {
    private static let last = Mutex<AppRef?>(nil)

    static func set(_ app: AppRef?) { last.withLock { $0 = app } }

    /// The cached app, else the system's answer for the cold start before any activation was seen.
    static func current() -> AppRef? { last.withLock { $0 } ?? NSWorkspace.shared.frontmostApplication.map(AppRef.init) }
}

/// The top window of an app, with the title the window server reports (nil when it will not say).
struct WindowRef: Sendable, Equatable {
    var app: AppRef
    var title: String?
}

/// Everything the capture loop reads from the machine. The system set is `.system`; tests swap in fakes, so no screen is needed.
struct CaptureSources: Sendable {
    var now: @Sendable () -> Date
    /// Screen Recording and Accessibility, both of which capture needs.
    var hasPermissions: @Sendable () -> Bool
    var frontApp: @Sendable () -> AppRef?
    var displays: @Sendable () -> [CGDirectDisplayID]
    /// The display holding the front window of the app with that pid.
    var display: @Sendable (pid_t) -> CGDirectDisplayID?
    var topWindow: @Sendable (CGDirectDisplayID) -> WindowRef?
    var read: @Sendable (pid_t) async -> ScreenText?
    /// `hidden` cuts whole apps out of the pixels; `hidesWindow` (owner bundle ID, title) cuts single windows, focused or not.
    var still: @Sendable (_ display: CGDirectDisplayID, _ hidden: [String], _ hidesWindow: (String, String?) -> Bool, _ maxEdge: Int, _ quality: Double, _ file: URL) async throws -> CGImage
    /// `screenGranted` tells the probe the caller just found Screen Recording granted, so it skips its own check.
    var probe: @Sendable (_ display: CGDirectDisplayID, _ hidden: [String], _ hidesWindow: (String, String?) -> Bool, _ screenGranted: Bool) async throws -> PixelSignature
    var ocr: @Sendable (CGImage) async -> String

    static let system = CaptureSources(
        now: { Date() },
        hasPermissions: { CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() },
        frontApp: { FrontApp.current() },
        displays: { Screens.active() },
        display: { pid in Screens.entries().first { $0.pid == pid }.flatMap { Screens.display(of: $0.bounds) } },
        topWindow: { display in
            Screens.entries().lazy.filter { Screens.display(of: $0.bounds) == display }
                .compactMap { entry in NSRunningApplication(processIdentifier: entry.pid).map { WindowRef(app: AppRef($0), title: entry.title) } }.first
        },
        read: { await ScreenTextReader.read(pid: $0) },
        still: { try await ScreenCapture.still(display: $0, extraExcluded: $1, hidesWindow: $2, maxEdge: $3, quality: $4, savingTo: $5) },
        probe: { try await ScreenCapture.probe(display: $0, extraExcluded: $1, hidesWindow: $2, screenGranted: $3) },
        ocr: { await ScreenTextReader.ocr($0) }
    )
}

extension AppRef {
    init(_ app: NSRunningApplication) { self.init(pid: app.processIdentifier, name: app.localizedName ?? "", bundleID: app.bundleIdentifier ?? "") }
}

/// Display and window geometry from the window server, which any thread may ask.
enum Screens {
    /// A window with its owner's pid only, which is all most lookups need.
    struct Entry: Equatable { var pid: pid_t; var title: String?; var bounds: CGRect }

    static func active() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// The display holding the center of `bounds`, else the main display.
    static func display(of bounds: CGRect) -> CGDirectDisplayID? {
        active().first { CGDisplayBounds($0).contains(CGPoint(x: bounds.midX, y: bounds.midY)) } ?? CGMainDisplayID()
    }

    /// Ordinary on-screen windows, front to back, without looking up the owning apps. O(windows).
    static func entries() -> [Entry] {
        entries(from: CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
    }

    static func entries(from info: [[String: Any]]) -> [Entry] {
        info.compactMap { entry in
            guard entry[kCGWindowLayer as String] as? Int == 0, (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let rect = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  rect.width > 40, rect.height > 40 else { return nil }
            return Entry(pid: pid, title: entry[kCGWindowName as String] as? String, bounds: rect)
        }
    }
}
