import AppKit
import Foundation
import RHome
import os
import RChat

struct LaunchedApp: Sendable {
    let pid: pid_t
    let bundleID: String
    let name: String
}

enum AppLauncher {
    static let searchFolders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                                NSHomeDirectory() + "/Applications"]
    /// Seconds after a launch in which an app handed files or arguments may activate itself a second time, from its open handler.
    static let slowActivationWindow = 2.5
    static let launchTimeout = Duration.seconds(30)
    static let windowWait = Duration.seconds(3)
    static let windowPoll = Duration.milliseconds(100)

    /// A bundle ID, an absolute path to a `.app`, or an app's name in the usual folders, whatever its case or a missing `.app`; failing that, the one app whose name contains it,
    /// or a bundle ID given as a name. O(search folders x entries).
    static func locate(bundleID: String?, name: String?) -> URL? {
        if let bundleID { return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        if name.hasPrefix("/") { return FileManager.default.fileExists(atPath: name) ? URL(fileURLWithPath: name) : nil }
        let file = name.hasSuffix(".app") ? name : name + ".app"
        if let exact = searchFolders.map({ URL(fileURLWithPath: $0).appendingPathComponent(file) }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) { return exact }
        let wanted = file.folded
        let apps = searchFolders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: folder).appendingPathComponent($0) }
        }
        if let same = apps.first(where: { $0.lastPathComponent.folded == wanted }) { return same }
        let partial = apps.filter { $0.lastPathComponent.folded.contains(name.folded) }
        if partial.count == 1 { return partial[0] }
        return name.contains(".") ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) : nil
    }

    /// A path or an address: a value with a scheme, such as `x-apple.systempreferences:` or `https://`, is a URL, anything else is a path. Nil for a value that claims to be a URL and is not one.
    static func url(_ text: String) -> URL? {
        if !text.hasPrefix("/"), let url = URL(string: text), url.scheme != nil, url.host != nil || !url.path.isEmpty { return url }
        return text.contains("://") ? nil : URL(fileURLWithPath: text)
    }

    /// Opens a URL in the app that handles its scheme and lets that app take the front.
    static func openWithHandler(_ url: URL) async throws -> LaunchedApp {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        ComputerTrace.focus("AppLauncher.openWithHandler (activates: true)", detail: url.scheme ?? "")
        let running = try await NSWorkspace.shared.open(url, configuration: configuration)
        return LaunchedApp(pid: running.processIdentifier, bundleID: running.bundleIdentifier ?? "", name: running.localizedName ?? url.scheme ?? "")
    }

    /// Opens an app and lets it take the front: Rick works in it next, so the front is not held back for the app that had it.
    static func launch(_ application: URL, urls: [URL], arguments: [String], newInstance: Bool) async throws -> LaunchedApp {
        try await ComputerPhase.measure("computer.launch.open") { try await withThrowingTaskGroup(of: LaunchedApp?.self) { group in
            group.addTask { try await start(application, urls: urls, arguments: arguments, newInstance: newInstance) }
            group.addTask { try await Task.sleep(for: launchTimeout); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let launched = first else { throw SoftFailure("\(application.lastPathComponent) did not finish launching within \(launchTimeout.components.seconds) s.") }
            return launched
        } }
    }

    private static func start(_ application: URL, urls: [URL], arguments: [String], newInstance: Bool) async throws -> LaunchedApp {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        ComputerTrace.focus("AppLauncher.launch openApplication(activates: true)", detail: application.lastPathComponent)
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = newInstance
        configuration.arguments = arguments
        let running = urls.isEmpty ? try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
                                   : try await NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: configuration)
        return LaunchedApp(pid: running.processIdentifier, bundleID: running.bundleIdentifier ?? "", name: running.localizedName ?? application.deletingPathExtension().lastPathComponent)
    }
}

/// Counts activations Rick itself asked for, so an app that came forward because of Rick is never sent back.
enum FocusEpoch {
    private static let value = OSAllocatedUnfairLock(initialState: 0)
    static var current: Int { value.withLock { $0 } }
    static func noteIntentional() { value.withLock { $0 += 1 } }
}

/// One launch's right to undo an activation. The first activation it declines to undo ends that right for good, so a user's own switch is never reverted later.
final class UndoWatch: Sendable {
    /// A hardware click or modifier change this recently before an activation may be the user's own switch. Events Rick posts do not count.
    static let userSwitchWindow = 1.0

    private let epoch: @Sendable () -> Int
    private let userSwitched: @Sendable () -> Bool
    private let armedAt: Int
    private let left = OSAllocatedUnfairLock(initialState: false)

    init(epoch: @escaping @Sendable () -> Int = { FocusEpoch.current }, userSwitched: @escaping @Sendable () -> Bool = UndoWatch.userSwitchedRecently) {
        self.epoch = epoch; self.userSwitched = userSwitched; armedAt = epoch()
    }

    func mayUndo() -> Bool {
        left.withLock { left in
            if !left, armedAt == epoch(), !userSwitched() { return true }
            left = true
            return false
        }
    }

    static func userSwitchedRecently() -> Bool {
        [CGEventType.leftMouseDown, .rightMouseDown, .flagsChanged].contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < userSwitchWindow }
    }
}

/// Gives the front back to the app that held it when a launched app activates itself. It watches activations as they happen, reverts each at most once,
/// and reacts only to the launched app, only while its lease runs, and only if the user has not touched the mouse or a modifier since it was armed.
final class FocusStealPreventer: @unchecked Sendable {
    /// No lease outlives this, whatever the caller asks for.
    static let hardCap = Duration.seconds(5)
    static let maxUndos = 3

    private struct State { var launched: pid_t?; var seen: Set<pid_t> = []; var until: ContinuousClock.Instant?; var undone = 0 }

    private let prior: pid_t?
    private let watch: UndoWatch
    private let restore: @Sendable (pid_t) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var token: (any NSObjectProtocol)?

    /// Armed on creation, before the launch: an app can activate before the launch call returns, and its pid is not known until then.
    init(prior: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier, watch: UndoWatch = UndoWatch(),
         restore: @escaping @Sendable (pid_t) -> Void = { ComputerTrace.focus("FocusStealPreventer undo", target: $0); NSRunningApplication(processIdentifier: $0)?.activate() }) {
        self.prior = prior; self.watch = watch; self.restore = restore
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.activated(app.processIdentifier) }
        }
    }

    deinit { finish() }

    /// Holds the lease on `launched` for `span` (capped), then reports whether the prior app is in front. Nil when nothing was in front to give back.
    func hold(launched: pid_t, for span: Duration) async -> Bool? {
        guard let prior, prior != launched else { return nil }
        let replay = state.withLock { state -> Bool in
            state.launched = launched
            state.until = .now + min(span, Self.hardCap)
            return state.seen.contains(launched)
        }
        if replay { activated(launched) }
        try? await Task.sleep(for: min(span, Self.hardCap))
        finish()
        return NSWorkspace.shared.frontmostApplication?.processIdentifier != launched
    }

    func finish() {
        if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        token = nil
        state.withLock { $0.until = nil }
    }

    /// Sends the front back once if `pid` is the launched app activating inside its lease. Before the launch's pid is known, activations are only noted.
    func activated(_ pid: pid_t) {
        let live = state.withLock { state -> Bool in
            guard let launched = state.launched else { state.seen.insert(pid); return false }
            guard launched == pid, let until = state.until, .now < until, state.undone < Self.maxUndos else { return false }
            state.undone += 1
            return true
        }
        if live, let prior, watch.mayUndo() { restore(prior) }
    }
}

extension RickComputerDriver {
    func launchApp(_ args: ComputerArguments) async throws -> JSONValue {
        let bundleID = args.string("bundle_id"), name = args.string("name")
        guard bundleID != nil || name != nil else { throw ComputerRefusal("invalid_arguments", "launch_app needs bundle_id or name.", next: "launch_app") }
        let urls = (args.strings("urls") ?? []).map(AppLauncher.url)
        guard !urls.contains(where: { $0 == nil }) else { throw ComputerRefusal("invalid_arguments", "urls holds a value that is neither a path nor a URL.") }
        let located = AppLauncher.locate(bundleID: bundleID, name: name)
        guard located != nil || !urls.isEmpty else {
            throw ComputerRefusal("app_not_found", "\(bundleID ?? name ?? "") is not installed: no app with that name or bundle id was found. Check the name with apps, or pass its bundle id or the path to its .app.")
        }
        let label = located?.lastPathComponent ?? "the urls"
        let app: LaunchedApp
        do {
            if let located {
                app = try await AppLauncher.launch(located, urls: urls.compactMap { $0 }, arguments: args.strings("additional_arguments") ?? [],
                                                   newInstance: args.bool("creates_new_application_instance") == true)
            } else {
                let targets = urls.compactMap { $0 }
                for url in targets.dropLast() { _ = try await host.openURL(url) }
                app = try await host.openURL(targets[targets.count - 1])
            }
        } catch is CancellationError { throw CancellationError() }
        catch { return ComputerReply.failure("Could not launch \(label): \(error.localizedDescription)", ["error": .string("launch_failed")]) }

        let windows = await ComputerPhase.measure("computer.launch.windows") { await readyWindows(of: app.pid) }
        var text = "Launched \(app.name) (pid \(app.pid))."
        if !windows.isEmpty {
            text += "\n\nWindows:" + windows.map { "\n- " + ($0.title.isEmpty ? "(no title)" : "\"\($0.title)\"") + " [window_id: \($0.windowID)]" }.joined()
            text += "\n-> Call get_window_state(pid: \(app.pid), window_id) to inspect."
        }
        let data: [String: JSONValue] = ["pid": .int(Int(app.pid)), "bundle_id": .string(app.bundleID), "name": .string(app.name), "windows": .array(windows.map(\.json)),
            "launch_state": .object(["requested": .bool(true), "process_running": .bool(true), "window_ready": .bool(!windows.isEmpty)])]
        return ComputerReply.success(text, data)
    }

    /// A launched app's windows on screen, front to back, waiting briefly for the first one to appear. An app with none, as TextEdit with no document, has only off-screen helpers.
    private func readyWindows(of pid: pid_t) async -> [WindowRecord] {
        let clock = ContinuousClock(), end = clock.now + AppLauncher.windowWait
        while true {
            let windows = host.windows().filter { $0.pid == pid && $0.layer == 0 && $0.isOnScreen }.sorted { $0.zIndex > $1.zIndex }
            if !windows.isEmpty || clock.now >= end { return windows }
            do { try await Task.sleep(for: AppLauncher.windowPoll) } catch { return windows }
        }
    }
}

/// Opens a URL in its handler without activating it. A handler that comes forward anyway is sent back to the app that held the front.
public enum BackgroundOpen {
    /// With `application`, the URL goes to that app instead of the system's default handler for its scheme.
    public static func open(_ url: URL, with application: URL? = nil) async throws {
        let preventer = FocusStealPreventer()
        defer { preventer.finish() }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        ComputerTrace.focus("BackgroundOpen.open (activates: false)", detail: url.scheme ?? "")
        let app = if let application { try await NSWorkspace.shared.open([url], withApplicationAt: application, configuration: configuration) } else { try await NSWorkspace.shared.open(url, configuration: configuration) }
        _ = await preventer.hold(launched: app.processIdentifier, for: .seconds(AppLauncher.slowActivationWindow))
    }
}
