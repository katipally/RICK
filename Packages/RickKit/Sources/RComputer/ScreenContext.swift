import AppKit
import ApplicationServices
import RChat
import ScreenCaptureKit
import os

/// Remembers the app the person was using before opening Rick. No screen capture or AX reads
/// happen while monitoring.
@MainActor
public final class ScreenContextMonitor {
    public static let shared = ScreenContextMonitor()
    private var observer: NSObjectProtocol?
    nonisolated private static let lastPID = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
    private var lastApp: NSRunningApplication? { Self.lastPID.withLock { $0 }.flatMap(NSRunningApplication.init(processIdentifier:)) }

    public func start() {
        guard observer == nil else { return }
        remember(NSWorkspace.shared.frontmostApplication)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.remember(app) }
        }
    }
    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier, Self.isWorkApp(app) else { return }
        Self.lastPID.withLock { $0 = app.processIdentifier }
    }
    func target(bundleID: String) -> NSRunningApplication? {
        if !bundleID.isEmpty {
            return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == own || !Self.isWorkApp($0) ? nil : $0.processIdentifier }
        let running = { NSRunningApplication(processIdentifier: $0).map { !$0.isTerminated } ?? false }
        if let pid = ComputerTarget.select(target: ComputerTarget.pid, isRunning: running, fallback: front),
           let app = NSRunningApplication(processIdentifier: pid) { return app }
        return lastApp.flatMap { $0.isTerminated ? nil : $0 }
    }

    /// The app the person is using: the one in front, or the last one before Rick when Rick is in front.
    var frontApp: NSRunningApplication? { Self.frontPID.flatMap(NSRunningApplication.init(processIdentifier:)) }

    /// `frontApp`'s pid, readable off the main actor, so what the model is told is in front never differs from what is captured.
    nonisolated static var frontPID: pid_t? {
        frontPID(frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier, last: lastPID.withLock { $0 }, own: ProcessInfo.processInfo.processIdentifier) {
            NSRunningApplication(processIdentifier: $0).map { !$0.isTerminated && isWorkApp($0) } ?? false
        }
    }

    /// A regular app that is not a system prompt agent, so a permission dialog on screen never becomes the app the person is using.
    nonisolated static func isWorkApp(_ app: NSRunningApplication) -> Bool { isWorkApp(policy: app.activationPolicy, bundleID: app.bundleIdentifier) }

    nonisolated static func isWorkApp(policy: NSApplication.ActivationPolicy, bundleID: String?) -> Bool {
        policy == .regular && !KnownApps.systemUI.contains(bundleID?.lowercased() ?? "")
    }

    nonisolated static func frontPID(frontmost: pid_t?, last: pid_t?, own: pid_t, usable: (pid_t) -> Bool) -> pid_t? {
        [frontmost, last].compactMap { $0 }.first { $0 != own && usable($0) }
    }

    /// Apps to read first: the one in front now, then the last one used before Rick.
    var recentApps: [NSRunningApplication] {
        let own = ProcessInfo.processInfo.processIdentifier
        let held = ComputerTarget.pid.flatMap(NSRunningApplication.init(processIdentifier:))
        return [held, NSWorkspace.shared.frontmostApplication, lastApp].compactMap { $0 }.filter { $0.processIdentifier != own && !$0.isTerminated && !KnownApps.systemUI.contains($0.bundleIdentifier?.lowercased() ?? "") }
    }

    /// App identity only; does not read a window, selection or screen contents.
    public var targetHint: String {
        guard let app = target(bundleID: ""), let id = app.bundleIdentifier else { return "" }
        return "App used before Rick, bundleID (JSON): \(JSONValue.string(id).json)\nThis is only the app's identity, not a screen observation or permission to act."
    }
}

struct ScreenContextCapture: Sendable {
    /// Bundle ID of the captured window's app; empty for a whole-display capture.
    let app: String
    let title: String
    let image: CGImage
    /// The part of the desktop the image shows, in global Quartz points: the same space accessibility frames and board anchors use. The image spans exactly this area, at any scale.
    let region: CGRect
}

/// A window as the picker sees it, so selection is testable without a WindowServer.
struct ScreenWindow: Equatable, Sendable {
    let id: Int
    let pid: pid_t
    let layer: Int
    let width: Double
    let height: Double
    var origin = CGPoint.zero
    var frame: CGRect { CGRect(origin: origin, size: CGSize(width: width, height: height)) }
}

enum ScreenTarget {
    /// The front-most ordinary window of the first preferred app that has one, else of any app not excluded.
    /// `order` lists window IDs front to back; a window missing from it ranks last. O(n).
    static func pick(_ windows: [ScreenWindow], frontToBack order: [Int], preferring preferred: [pid_t], excluding excluded: Set<pid_t>) -> ScreenWindow? {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let eligible = windows.filter { $0.layer == 0 && $0.width > 40 && $0.height > 40 && !excluded.contains($0.pid) }
        func front(_ list: [ScreenWindow]) -> ScreenWindow? { list.min { rank[$0.id, default: .max] < rank[$1.id, default: .max] } }
        for pid in preferred { if let window = front(eligible.filter { $0.pid == pid }) { return window } }
        return front(eligible)
    }

    /// The panels of `window`'s app that a capture of the window alone leaves out. `windows` are on screen. O(n).
    static func panels(of window: ScreenWindow, among windows: [ScreenWindow]) -> [ScreenWindow] {
        windows.filter { $0.pid == window.pid && $0.id != window.id && WindowCatalog.panelLayers.contains($0.layer) && $0.width > 40 && $0.height > 40 }
    }
}

/// Apps whose windows Rick never captures or offers.
public enum SensitiveApps {
    private static let extra = OSAllocatedUnfairLock<@Sendable () -> [String]>(initialState: { [] })

    /// Where the user's own additions come from, read at each use so every capture path honors a change in Settings.
    public static func useExtra(_ read: @escaping @Sendable () -> [String]) { extra.withLock { $0 = read } }

    public static func contains(bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return SensitiveAppList.builtIn.contains(id) || extra.withLock { $0 }().contains { $0.lowercased() == id }
    }

    /// The built-in list, its name markers and the user's additions.
    public static func covers(bundleID: String, name: String) -> Bool { covers(bundleID: bundleID, name: name, extra: extra.withLock { $0 }()) }

    /// The built-in list, its name markers (banks, brokerages, crypto) and `extra` bundle IDs the user added.
    public static func covers(bundleID: String, name: String, extra: [String]) -> Bool {
        SensitiveAppList(extra: extra).covers(bundleID: bundleID, name: name)
    }

    public static func coversHost(_ host: String) -> Bool { SensitiveAppList(extra: extra.withLock { $0 }()).coversHost(host) }

    /// A System Settings window to cut out of a capture even when unfocused: a privacy pane, or any window whose title cannot be read.
    public static func hidesWindow(bundleID: String, title: String?) -> Bool {
        SensitiveAppList().hidesWindow(bundleID: bundleID, title: title)
    }

    /// Apps a display capture must leave out: Rick, every covered app, and any app with a window `hidesWindow` flags. Rick's own windows, the agent cursor among them, are never in
    /// one of Rick's captures. O(apps + windows).
    static func hiddenApps(in content: SCShareableContent, ownPID: pid_t) -> [SCRunningApplication] {
        let windows = content.windows.compactMap { window in window.owningApplication.map { (pid: $0.processID, bundleID: $0.bundleIdentifier, title: window.title) } }
        let hidden = hiddenPIDs(apps: content.applications.map { (pid: $0.processID, bundleID: $0.bundleIdentifier, name: $0.applicationName) }, windows: windows, ownPID: ownPID)
        return content.applications.filter { hidden.contains($0.processID) }
    }

    static func hiddenPIDs(apps: [(pid: pid_t, bundleID: String, name: String)], windows: [(pid: pid_t, bundleID: String, title: String?)], ownPID: pid_t) -> Set<pid_t> {
        var hidden: Set<pid_t> = [ownPID]
        for window in windows where hidesWindow(bundleID: window.bundleID, title: window.title) { hidden.insert(window.pid) }
        for app in apps where covers(bundleID: app.bundleID, name: app.name) { hidden.insert(app.pid) }
        return hidden
    }
}

/// Off the main actor throughout, so a capture never holds a frame: only the few reads of the main-actor monitor and of the screen list hop there.
nonisolated struct MacScreenContextReader {
    @concurrent func capture(bundleID: String, maxPixels: Int, limit: ImageBudget.Limit) async throws -> ScreenContextCapture {
        guard CGPreflightScreenCaptureAccess() else { throw SoftFailure(ComputerPermissions.screenRecordingMessage) }
        do { return try await read(bundleID: bundleID, maxPixels: maxPixels, limit: limit) }
        catch { throw WindowCapture.softened(error) }
    }

    private func read(bundleID: String, maxPixels: Int, limit: ImageBudget.Limit) async throws -> ScreenContextCapture {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let (named, recent) = await MainActor.run { (bundleID.isEmpty ? nil : ScreenContextMonitor.shared.target(bundleID: bundleID), ScreenContextMonitor.shared.recentApps) }
        if !bundleID.isEmpty {
            guard let named, named.processIdentifier != ownPID else {
                throw SoftFailure("No app is selected.")
            }
        }
        let leading = named ?? recent.first
        guard !(leading.map { SensitiveApps.covers(bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") } ?? false) else {
            throw SoftFailure("Rick does not capture sensitive apps such as password managers, banks or the sign-in screen.")
        }
        let content = try await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let hidden = SensitiveApps.hiddenApps(in: content, ownPID: ownPID)
        let windows = content.windows.compactMap { window in
            window.owningApplication.map { ScreenWindow(id: Int(window.windowID), pid: $0.processID, layer: window.windowLayer, width: window.frame.width, height: window.frame.height, origin: window.frame.origin) }
        }
        // The WindowServer order, unlike a window ID sort, identifies an app's front window.
        let order = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let picked = ScreenTarget.pick(named.map { app in windows.filter { $0.pid == app.processIdentifier } } ?? windows, frontToBack: order,
                                       preferring: recent.map(\.processIdentifier), excluding: Set(hidden.map(\.processID)))
        guard let picked, let window = content.windows.first(where: { Int($0.windowID) == picked.id }),
              let app = NSRunningApplication(processIdentifier: picked.pid), let id = app.bundleIdentifier else {
            if let named {
                let name = named.localizedName ?? "That app"
                throw SoftFailure("\(name) has no visible window on this Space. Rick does not read a different app in its place.")
            }
            return try await display(of: content, excluding: hidden, watching: leading, maxPixels: maxPixels, limit: limit)
        }
        try await rejectSecureFocus(app)
        let title = window.title ?? ""
        let panels = ScreenTarget.panels(of: picked, among: windows).compactMap { panel in content.windows.first { Int($0.windowID) == panel.id } }
        let image: CGImage, region: CGRect
        if let display = panels.isEmpty ? nil : Self.display(of: window, in: content) {
            // A window-only filter leaves out the app's floating panels, so the window and its panels are captured together, cropped to what they cover.
            let shown = [window] + panels.filter { $0.frame.intersects(display.frame) }
            let area = shown.dropFirst().reduce(window.frame) { $0.union($1.frame) }.intersection(display.frame)
            let crop = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            image = try await snapshot(SCContentFilter(display: display, including: shown), points: area.size, maxPixels: maxPixels, limit: limit, sourceRect: crop)
            region = area
        } else {
            image = try await snapshot(SCContentFilter(desktopIndependentWindow: window), points: window.frame.size, maxPixels: maxPixels, limit: limit, windowOnly: true)
            region = window.frame
        }
        guard !app.isTerminated else { throw SoftFailure("The selected app closed during capture. Observe again.") }
        return ScreenContextCapture(app: id, title: title, image: image, region: region)
    }

    private static func display(of window: SCWindow, in content: SCShareableContent) -> SCDisplay? {
        let middle = CGPoint(x: window.frame.midX, y: window.frame.midY)
        return content.displays.first { $0.frame.contains(middle) }
    }

    /// Last resort when no app window qualifies: the display under the pointer, without Rick or password managers.
    private func display(of content: SCShareableContent, excluding hidden: [SCRunningApplication], watching app: NSRunningApplication?, maxPixels: Int, limit: ImageBudget.Limit) async throws -> ScreenContextCapture {
        let screenID = await MainActor.run {
            let pointer = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
            return screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        }
        guard let display = content.displays.first(where: { $0.displayID == screenID }) ?? content.displays.first else {
            throw SoftFailure("No display is available to capture. Ask the user to describe what they see.")
        }
        if let app { try await rejectSecureFocus(app) }
        let points = display.frame.size
        let filter = SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: [])
        return ScreenContextCapture(app: "", title: "", image: try await snapshot(filter, points: points, maxPixels: maxPixels, limit: limit), region: display.frame)
    }

    private func rejectSecureFocus(_ app: NSRunningApplication) async throws {
        guard AXIsProcessTrusted() else { return }
        let secure = try await bounded(1) {
            SystemComputerBackend().focused(pid: app.processIdentifier)?.node().isSecure ?? false
        }
        guard secure == false else { throw SoftFailure("Screen capture stopped: a secure field is focused or its state could not be checked.") }
    }

    nonisolated(nonsending) private func snapshot(_ filter: SCContentFilter, points: CGSize, maxPixels: Int, limit: ImageBudget.Limit, sourceRect: CGRect? = nil, windowOnly: Bool = false) async throws -> CGImage {
        let scale = CGFloat(filter.pointPixelScale)
        let size = ImageBudget.shown(CGSize(width: points.width * scale, height: points.height * scale), maxPixels: maxPixels, limit: limit)
        let image = try await ScreenshotTimeout.captureImage(filter, .still(width: max(1, Int(size.width)), height: max(1, Int(size.height)), sourceRect: sourceRect, windowOnly: windowOnly))
        try Task.checkCancellation()
        return image
    }
}
