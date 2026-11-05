import AppKit
import Foundation
import RChat

struct LaunchedApp: Sendable {
    let pid: pid_t
    let bundleID: String
    let name: String
    /// Whether the app it came in front of is back in front. Nil when nothing was in front to give it back to.
    let focusKept: Bool?
}

enum AppLauncher {
    static let searchFolders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                                NSHomeDirectory() + "/Applications"]
    /// Seconds after launch in which an app may still activate itself, and the longer span for an app handed files or arguments,
    /// whose open handler activates it a second time.
    static let activationWindow = 0.5
    static let slowActivationWindow = 2.5
    static let focusPoll = Duration.milliseconds(50)
    static let launchTimeout = Duration.seconds(30)
    static let windowWait = Duration.seconds(3)
    static let windowPoll = Duration.milliseconds(100)

    /// A bundle ID, an absolute path to a `.app`, or an app's name in the usual folders. O(search folders).
    static func locate(bundleID: String?, name: String?) -> URL? {
        if let bundleID { return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        if name.hasPrefix("/") { return FileManager.default.fileExists(atPath: name) ? URL(fileURLWithPath: name) : nil }
        let file = name.hasSuffix(".app") ? name : name + ".app"
        return searchFolders.map { URL(fileURLWithPath: $0).appendingPathComponent(file) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Opens an app without activating it, then gives the front back to whatever held it if the app takes it anyway.
    static func launch(_ application: URL, urls: [URL], arguments: [String], newInstance: Bool) async throws -> LaunchedApp {
        let prior = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let app = try await withThrowingTaskGroup(of: LaunchedApp?.self) { group in
            group.addTask { try await start(application, urls: urls, arguments: arguments, newInstance: newInstance) }
            group.addTask { try await Task.sleep(for: launchTimeout); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let launched = first else { throw SoftFailure("\(application.lastPathComponent) did not finish launching within \(launchTimeout.components.seconds) s.") }
            return launched
        }
        let kept = await holdFocus(launched: app.pid, prior: prior, window: urls.isEmpty && arguments.isEmpty ? activationWindow : slowActivationWindow)
        return LaunchedApp(pid: app.pid, bundleID: app.bundleID, name: app.name, focusKept: kept)
    }

    private static func start(_ application: URL, urls: [URL], arguments: [String], newInstance: Bool) async throws -> LaunchedApp {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = newInstance
        configuration.arguments = arguments
        let running = urls.isEmpty ? try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
                                   : try await NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: configuration)
        return LaunchedApp(pid: running.processIdentifier, bundleID: running.bundleIdentifier ?? "", name: running.localizedName ?? application.deletingPathExtension().lastPathComponent, focusKept: nil)
    }

    /// Polls the front app for `window` seconds and re-activates `prior` whenever `launched` takes the front. O(window / focusPoll) reads.
    private static func holdFocus(launched: pid_t, prior: pid_t?, window: Double) async -> Bool? {
        guard let prior, prior != launched else { return nil }
        let clock = ContinuousClock(), end = clock.now + .seconds(window)
        while clock.now < end {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == launched { NSRunningApplication(processIdentifier: prior)?.activate() }
            try? await Task.sleep(for: focusPoll)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier != launched
    }
}

extension RickComputerDriver {
    func launchApp(_ args: ComputerArguments) async throws -> JSONValue {
        let bundleID = args.string("bundle_id"), name = args.string("name")
        guard bundleID != nil || name != nil else { throw ComputerRefusal("invalid_arguments", "launch_app needs bundle_id or name.", next: "launch_app") }
        guard let application = AppLauncher.locate(bundleID: bundleID, name: name) else {
            throw ComputerRefusal("app_not_found", "No app found for \(bundleID ?? name ?? ""). Pass its bundle_id, or the path to its .app.")
        }
        let urls = (args.strings("urls") ?? []).map { $0.contains("://") ? URL(string: $0) : URL(fileURLWithPath: $0) }
        guard !urls.contains(where: { $0 == nil }) else { throw ComputerRefusal("invalid_arguments", "urls holds a value that is neither a path nor a URL.") }
        let app: LaunchedApp
        do {
            app = try await AppLauncher.launch(application, urls: urls.compactMap { $0 }, arguments: args.strings("additional_arguments") ?? [],
                                               newInstance: args.bool("creates_new_application_instance") == true)
        } catch is CancellationError { throw CancellationError() }
        catch { return ComputerReply.failure("Could not launch \(application.lastPathComponent): \(error.localizedDescription)", ["error": .string("launch_failed")]) }

        let windows = await readyWindows(of: app.pid)
        var text = "Launched \(app.name) (pid \(app.pid)) in background."
        if !windows.isEmpty {
            text += "\n\nWindows:" + windows.map { "\n- " + ($0.title.isEmpty ? "(no title)" : "\"\($0.title)\"") + " [window_id: \($0.windowID)]" }.joined()
            text += "\n-> Call get_window_state(pid: \(app.pid), window_id) to inspect."
        }
        var data: [String: JSONValue] = ["pid": .int(Int(app.pid)), "bundle_id": .string(app.bundleID), "name": .string(app.name), "windows": .array(windows.map(\.json)),
            "launch_state": .object(["requested": .bool(true), "process_running": .bool(true), "window_ready": .bool(!windows.isEmpty)])]
        if let kept = app.focusKept { data["self_activation_suppressed"] = .bool(kept) }
        return ComputerReply.success(text, data)
    }

    /// A launched app's windows, front to back, waiting briefly for the first one to appear.
    private func readyWindows(of pid: pid_t) async -> [WindowRecord] {
        let clock = ContinuousClock(), end = clock.now + AppLauncher.windowWait
        while true {
            let windows = host.windows().filter { $0.pid == pid && $0.layer == 0 }.sorted { $0.zIndex > $1.zIndex }
            if !windows.isEmpty || clock.now >= end { return windows }
            do { try await Task.sleep(for: AppLauncher.windowPoll) } catch { return windows }
        }
    }
}
