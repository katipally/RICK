import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RHome

/// `app_control` in `settings.json`, for a caller with no running app to ask (the CLI, a test): whether Rick may use the user's own pointer and keyboard,
/// bringing the app forward, for every gesture.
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
    /// Brings the app, and the one window when given, in front of everything. True once the app is frontmost and, for a window, proven its app's focused window.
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

/// Puts a window a person cannot see on screen the way a click in the Dock does: restored when minimized, then its app activated and the window raised, which makes
/// WindowServer switch to the window's Space. The wait for it is bounded.
enum WindowSurfacing {
    /// Longest wait for the window to show after the request. A Space switch animates for roughly half a second to a second and an app can take longer to answer. Not measured.
    static let wait = Duration.seconds(3)
    static let poll = Duration.milliseconds(50)

    /// Whether the window is on screen, now or within `wait` of `restore` and `activate`. O(wait / poll) reads of `onScreen`.
    @MainActor static func run(within wait: Duration = wait, onScreen: () async -> Bool, restore: () async -> Void, activate: () async -> Void) async -> Bool {
        if await onScreen() { return true }
        await restore()
        await activate()
        let deadline = ContinuousClock.now + wait
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if await onScreen() { return true }
            try? await Task.sleep(for: poll)
        }
        return await onScreen()
    }
}

struct SystemRealPointerHost: RealPointerHost {
    /// How long a request to come forward may take before it counts as refused.
    static let frontTimeout = Duration.milliseconds(900)
    private static let frontPoll = Duration.milliseconds(30)
    /// Longest wait for the app's focused window to be the one asked for after the front request, and the gap between reads (cua-driver's activation wait).
    static let focusWait = Duration.milliseconds(400)
    private static let focusPoll = Duration.milliseconds(10)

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

    /// A window that is minimized or on another Space is first put on screen (`WindowSurfacing`). With a window and WindowServer's front request available: the window's process is made front, then key, and its focus is proven through `holdsFocus` (a window that hosts a sheet counts) before anything is
    /// sent. The request goes out twice at most; an app that still has not focused the window is given up on, so nothing is sent into the wrong window.
    /// Without either, the app is activated and waited for. O(focusWait / focusPoll) accessibility reads.
    @MainActor func bringForward(pid: pid_t, window: Int?) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        let window = window.flatMap { $0 > 0 ? $0 : nil }
        FocusEpoch.noteIntentional()
        if app.isHidden { app.unhide() }
        // A turn's next action on the app already in front has nothing to bring forward.
        if window == nil, isFrontmost(pid: pid) { return true }
        let skyLight = SkyLightSymbols.system
        guard await surface(app, window: window) else { return false }
        // Asking again for the window that is already key can clear Chromium's page focus, so a keyboard focus that is already right is left alone (cua-driver's finding).
        if let window, await focused(window, of: pid, within: .zero) { return true }
        if let window, let id = UInt32(exactly: window), skyLight.setFrontProcess != nil, let psn = skyLight.serialNumber(window: id, pid: pid) {
            ComputerTrace.focus("RealPointer.bringForward SLPSSetFrontProcessWithOptions", target: pid, detail: "win \(window)")
            for _ in 0..<2 {
                _ = skyLight.setFront(psn, window: id)
                _ = skyLight.makeKey(window: id, pid: pid)
                await raise(pid: pid, window: window)
                if await focused(window, of: pid) { return true }
            }
            return false
        }
        ComputerTrace.focus("RealPointer.bringForward activate", target: pid, detail: "win \(window.map(String.init) ?? "-")")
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

    /// WindowServer's front process, which `NSWorkspace` lags behind after a front request.
    @MainActor private func isFront(_ pid: pid_t) -> Bool {
        (SkyLightSymbols.system.frontProcessPID() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier) == pid
    }

    /// Whether the app's key window is `window` or belongs to it. While a sheet is key, `AXFocusedWindow` is the sheet or missing, so a window that hosts a sheet holds focus when the focus is that sheet, one of its children, or absent.
    /// `NSWorkspace` does not see a WindowServer-level front change, so it is not the proof. O(windows + sheets).
    static func holdsFocus(_ window: Int, in app: any ComputerElement) -> Bool {
        let focus = app.element(kAXFocusedWindowAttribute)
        if focus?.windowID == window { return true }
        guard let target = app.elements("AXWindows").first(where: { $0.windowID == window }) else { return false }
        let sheets = target.elements("AXSheets")
        guard let focus else { return !sheets.isEmpty }
        return (sheets + target.children()).contains { focus.isSame(as: $0) } || target.isSame(as: focus)
    }

    /// The front process is the app and `holdsFocus`, read until `focusWait` is up.
    @MainActor private func focused(_ window: Int, of pid: pid_t, within wait: Duration = SystemRealPointerHost.focusWait) async -> Bool {
        let deadline = ContinuousClock.now + wait
        while true {
            if isFront(pid), await ComputerBlocking.run({ Self.holdsFocus(window, in: SystemComputerAX().application(pid: pid)) }) { return true }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: Self.focusPoll)
        }
    }

    @MainActor private func settled(_ pid: pid_t) async -> Bool {
        let deadline = ContinuousClock.now + Self.frontTimeout
        while ContinuousClock.now < deadline {
            if isFrontmost(pid: pid) { return true }
            try? await Task.sleep(for: Self.frontPoll)
        }
        return isFrontmost(pid: pid)
    }

    /// Nothing to do for a window already on screen. Otherwise it is restored through `AXMinimized`, and the app is fronted with the window id as a user-generated request (a
    /// no-windows request leaves the window on its Space), activated, marked `AXFrontmost`, and the window raised and focused, as the Dock does. The window is never moved to this Space.
    @MainActor private func surface(_ app: NSRunningApplication, window: Int?) async -> Bool {
        guard let window else { return true }
        let pid = app.processIdentifier
        return await WindowSurfacing.run(
            onScreen: { WindowCatalog.window(id: window)?.isOnScreen == true },
            restore: {
                await ComputerBlocking.run { _ = SystemComputerAX().application(pid: pid).elements("AXWindows").first { $0.windowID == window }?.write(kAXMinimizedAttribute, flag: false) }
            },
            activate: {
                let skyLight = SkyLightSymbols.system
                ComputerTrace.focus("RealPointer.surface SLPSSetFrontProcessWithOptions + activate", target: pid, detail: "win \(window)")
                if let id = UInt32(exactly: window), let psn = skyLight.serialNumber(window: id, pid: pid) { _ = skyLight.setFront(psn, window: id, options: SkyLightSymbols.userFrontOptions) }
                _ = app.activate(options: [])
                await raise(pid: pid, window: window, frontmost: true)
            })
    }

    /// Activating an app shows its front window, which is not always the one aimed at.
    /// `frontmost` also writes `AXFrontmost` on the app and `AXFocused` on the window, the accessibility way to activate that makes WindowServer follow the window to its Space.
    private func raise(pid: pid_t, window: Int?, frontmost: Bool = false) async {
        guard let window, AXIsProcessTrusted() else { return }
        await ComputerBlocking.run {
            let app = SystemComputerAX().application(pid: pid)
            if frontmost { _ = app.write(kAXFrontmostAttribute, flag: true) }
            guard let target = app.elements("AXWindows").first(where: { $0.windowID == window }) else { return }
            ComputerTrace.focus("RealPointer.raise AXRaise+AXMain", target: pid, detail: "win \(window)")
            _ = target.perform("AXRaise")
            _ = target.write(kAXMainAttribute, flag: true)
            if frontmost { _ = target.write(kAXFocusedAttribute, flag: true) }
        }
        try? await Task.sleep(for: .milliseconds(60))
    }
}
