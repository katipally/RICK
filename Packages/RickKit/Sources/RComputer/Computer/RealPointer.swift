import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RHome

/// `app_control` in `settings.json`, for a caller with no running app to ask (the CLI, a test): whether Rick may fall back to the user's own pointer and keyboard,
/// bringing the app forward, when the background route changed nothing or the app ignores it.
/// On when the file or the key is absent, as in Settings.
/// The app passes its live value instead. O(file size), a few hundred bytes.
enum ComputerPointerSetting {
    /// The setting as the user sees it in Settings, for the replies that point there.
    static let label = "Let Rick control apps"

    static func enabled(home: RickHome = .resolved()) -> Bool {
        guard let data = try? Data(contentsOf: home.settings) else { return true }
        return (try? RickSettings.decode(data).appControl) ?? true
    }
}

/// The parts of the machine a real gesture or run of keys touches, so a test can stand in for the HID tap, the user's pointer and the front app.
protocol RealPointerHost: Sendable {
    /// Mouse, wheel and key events alike.
    func post(_ event: CGEvent)
    /// Where the user's pointer is now, in screen points, top-left origin.
    var location: CGPoint { get }
    /// Where the system would leave the pointer after a move to `point`: the nearest spot on a display. The pointer never leaves the displays, so a point
    /// off them is not where it ends up.
    func onScreen(_ point: CGPoint) -> CGPoint
    /// Brings the app, and the one window when given, in front of everything. True once the app is frontmost.
    func bringForward(pid: pid_t, window: Int?) async -> Bool
    /// Whether `pid` is the frontmost app now.
    func isFrontmost(pid: pid_t) async -> Bool
}

extension RealPointerHost {
    func onScreen(_ point: CGPoint) -> CGPoint { point }
}

/// The user's pasteboard, so a paste can borrow it and give it back whole.
protocol ClipboardHost: Sendable {
    var changeCount: Int { get }
    /// Every type of every item, by type identifier. Nil when a type's data cannot be read (a file promise) or is too large to hold, so it could not be given back whole.
    func contents() -> [[String: Data]]?
    /// Replaces the pasteboard with `items`. Returns the change count the replacement made, taken with it, so a copy made a moment later is not mistaken for it.
    func write(_ items: [[String: Data]]) -> Int
}

struct SystemClipboard: ClipboardHost, @unchecked Sendable {
    /// The most pasteboard data a paste keeps to give back. Past it the pasteboard is not borrowed, and the text is typed, rather than copying a large image or a file's worth of data twice. Not measured.
    static let maxSavedBytes = 50_000_000
    var board: NSPasteboard = .general
    var maxBytes = SystemClipboard.maxSavedBytes

    var changeCount: Int { board.changeCount }

    /// O(bytes held), stopping at the first item that takes the total past `maxSavedBytes`.
    func contents() -> [[String: Data]]? {
        var total = 0
        var saved: [[String: Data]] = []
        for item in board.pasteboardItems ?? [] {
            var entry: [String: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                total += data.count
                guard total <= maxBytes else { return nil }
                entry[type.rawValue] = data
            }
            saved.append(entry)
        }
        return saved
    }

    func write(_ items: [[String: Data]]) -> Int {
        let count = board.clearContents()
        board.writeObjects(items.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
            return item
        })
        return count
    }
}

struct SystemRealPointerHost: RealPointerHost {
    /// How long a request to come forward may take before it counts as refused.
    static let frontTimeout = Duration.milliseconds(900)
    private static let frontPoll = Duration.milliseconds(30)

    func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }

    var location: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// O(displays) per event.
    func onScreen(_ point: CGPoint) -> CGPoint {
        let displays = ActiveDisplays.ids()
        guard !displays.isEmpty else { return point }
        return displays.map { id -> CGPoint in
            // The right and bottom edges belong to the next display, so the last point on this one is a pixel inside.
            let bounds = CGDisplayBounds(id)
            return CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX - 1), y: min(max(point.y, bounds.minY), bounds.maxY - 1))
        }.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }

    @MainActor func isFrontmost(pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    @MainActor func bringForward(pid: pid_t, window: Int?) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        ComputerTrace.focus("RealPointer.bringForward activate", target: pid, detail: "win \(window.map(String.init) ?? "-")")
        FocusEpoch.noteIntentional()
        if app.isHidden { app.unhide() }
        _ = app.activate(options: [])
        if await settled(pid) { await raise(pid: pid, window: window); return true }
        // A request from a background process can be turned down; LaunchServices activates on its own authority.
        if let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            ComputerTrace.focus("RealPointer.bringForward openApplication(activates: true)", target: pid)
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        guard await settled(pid) else { return false }
        await raise(pid: pid, window: window)
        return true
    }

    @MainActor private func settled(_ pid: pid_t) async -> Bool {
        let deadline = ContinuousClock.now + Self.frontTimeout
        while ContinuousClock.now < deadline {
            if isFrontmost(pid: pid) { return true }
            try? await Task.sleep(for: Self.frontPoll)
        }
        return isFrontmost(pid: pid)
    }

    /// Activating an app shows its front window, which is not always the one aimed at.
    private func raise(pid: pid_t, window: Int?) async {
        guard let window, AXIsProcessTrusted() else { return }
        await ComputerBlocking.run {
            let app = SystemComputerAX().application(pid: pid)
            guard let target = app.elements("AXWindows").first(where: { $0.windowID == window }) else { return }
            ComputerTrace.focus("RealPointer.raise AXRaise+AXMain", target: pid, detail: "win \(window)")
            _ = target.perform("AXRaise")
            _ = target.write(kAXMainAttribute, flag: true)
        }
        try? await Task.sleep(for: .milliseconds(60))
    }
}
