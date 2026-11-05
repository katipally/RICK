import AppKit
import Darwin
import Foundation
import os
import RHome

/// A Chromium-family browser Rick started with its own empty profile. Rick only ever drives and closes browsers it started itself.
final class OwnedBrowser: Sendable {
    let pid: pid_t
    /// The browser-level DevTools endpoint, on loopback.
    let endpoint: URL
    let profile: URL?

    init(pid: pid_t, endpoint: URL, profile: URL?) { self.pid = pid; self.endpoint = endpoint; self.profile = profile }

    /// Stops the browser and deletes its profile. The profile is Rick's own and empty of the user's data, so nothing is lost.
    func end() {
        kill(pid, SIGKILL)
        if let profile { try? FileManager.default.removeItem(at: profile) }
    }
}

/// The browsers Rick started in this process. Launching one is the only way a page becomes drivable: Rick does not attach to the user's own profile.
final class ChromiumHost: Sendable {
    typealias Launch = @Sendable (_ app: URL, _ arguments: [String]) async throws -> pid_t

    static let shared: ChromiumHost = {
        atexit { ChromiumHost.shared.endAll() }
        return ChromiumHost()
    }()
    /// Applications in the order Rick prefers them; beta and canary builds are other bundle ids and are never used.
    static let bundleIDs = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "org.chromium.Chromium"]
    static let endpointWait = Duration.seconds(15)
    static let endpointPoll = Duration.milliseconds(100)
    /// Profiles left by a Rick that quit without cleaning up are swept after this long.
    static let staleProfileAge: TimeInterval = 24 * 60 * 60
    static let profilePrefix = "isolated-"

    private let launch: Launch
    private let applications: @Sendable () -> [URL]
    private let profileRoot: @Sendable () -> URL
    private let owned = OSAllocatedUnfairLock(initialState: [pid_t: OwnedBrowser]())

    init(launch: @escaping Launch = ChromiumHost.launchWithoutActivating,
         applications: @escaping @Sendable () -> [URL] = { ChromiumHost.bundleIDs.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } },
         profileRoot: @escaping @Sendable () -> URL = { RickHome.resolved().browser.appendingPathComponent("computer", isDirectory: true) }) {
        self.launch = launch; self.applications = applications; self.profileRoot = profileRoot
    }

    func browser(pid: pid_t) -> OwnedBrowser? { owned.withLock { $0[pid] } }

    func adopt(_ browser: OwnedBrowser) { owned.withLock { $0[browser.pid] = browser } }

    /// Browsers die with Rick: they hold no user data and nothing else would ever close them.
    func endAll() { owned.withLock { browsers in browsers.values.forEach { $0.end() }; browsers = [:] } }

    /// Starts a separate browser with `--remote-debugging-port=0` and a fresh profile under Rick's home, and waits for it to say where it listens.
    /// It is opened without activating, so the user's front app keeps the keyboard.
    func launchIsolated() async throws -> OwnedBrowser {
        guard let app = applications().first else {
            throw ComputerRefusal("browser_route_unavailable", "No Chromium-family browser is installed (Google Chrome, Microsoft Edge, Brave or Chromium), so an isolated browser cannot be started.")
        }
        let root = profileRoot()
        Self.sweepStaleProfiles(in: root)
        let profile = root.appendingPathComponent(Self.profilePrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pid: pid_t
        do { pid = try await launch(app, Self.arguments(profile: profile)) }
        catch {
            try? FileManager.default.removeItem(at: profile)
            throw ComputerRefusal("browser_route_unavailable", "The isolated browser could not be started: \(error.localizedDescription)")
        }
        guard let endpoint = await Self.waitForEndpoint(in: profile, pid: pid) else {
            kill(pid, SIGKILL)
            try? FileManager.default.removeItem(at: profile)
            throw ComputerRefusal("browser_requires_setup", "The isolated browser started but did not expose a loopback DevTools endpoint in time, so it was closed.")
        }
        let browser = OwnedBrowser(pid: pid, endpoint: endpoint, profile: profile)
        adopt(browser)
        return browser
    }

    static func arguments(profile: URL) -> [String] {
        ["--remote-debugging-port=0", "--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
         "--disable-component-update", "--disable-default-apps", "--disable-extensions", "about:blank"]
    }

    private static func waitForEndpoint(in profile: URL, pid: pid_t) async -> URL? {
        let deadline = ContinuousClock.now + endpointWait
        let file = profile.appendingPathComponent("DevToolsActivePort")
        while ContinuousClock.now < deadline, !Task.isCancelled, kill(pid, 0) == 0 {
            if let text = try? String(contentsOf: file, encoding: .utf8), let endpoint = DevToolsEndpoint.parse(text) { return endpoint }
            try? await Task.sleep(for: endpointPoll)
        }
        return nil
    }

    /// Opens a second instance of the app with these arguments through Launch Services, which starts it behind the user's work.
    static func launchWithoutActivating(app: URL, arguments: [String]) async throws -> pid_t {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        configuration.arguments = arguments
        let running = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        return running.processIdentifier
    }

    private static func sweepStaleProfiles(in root: URL) {
        let files = FileManager.default
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders where folder.lastPathComponent.hasPrefix(profilePrefix) {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, Date().timeIntervalSince(modified) > staleProfileAge { try? files.removeItem(at: folder) }
        }
    }
}
