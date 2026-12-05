import AppKit
import Foundation
import Observation
import RApps
import RChat
import RCore
import RModels

/// Where one app's CLI is in being made.
enum AppConnectPhase: Equatable, Sendable {
    case probing, designing, checking
    case done(commands: Int, issues: [String])
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .probing, .designing, .checking: true
        case .done, .failed: false
        }
    }
}

/// The app CLIs on this Mac and the apps that could get one. One generation per app at a time; a map is replaced only after a new one passed its checks.
@MainActor @Observable
final class AppConnector {
    /// Probes the app, asks the model and checks the reply, reporting each step to `progress`. Replaceable so tests need no model.
    typealias Build = @MainActor @Sendable (_ appURL: URL, _ progress: @MainActor @Sendable (AppConnectPhase) -> Void) async throws -> AppMapValidation

    static let rescanAfter: TimeInterval = 10 * 60

    let store: AppMapStore
    private(set) var maps: [AppMap] = []
    private(set) var phases: [String: AppConnectPhase] = [:]
    /// Nil until the first scan ends.
    private(set) var installed: [MacApp]?
    private(set) var channels: [String: AppChannels] = [:]
    private(set) var scanning = false
    @ObservationIgnored private let build: Build
    @ObservationIgnored private var running: [String: Task<(map: AppMap, issues: [String]), any Error>] = [:]
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var scannedAt: Date?
    @ObservationIgnored private var scan: Task<Void, Never>?
    @ObservationIgnored private var cache: [String: Cached] = [:]

    private struct Cached: Sendable { var modified: Date; var pathStamp: [Date]; var channels: AppChannels }

    init(store: AppMapStore, build: @escaping Build) {
        self.store = store
        self.build = build
    }

    func reload() async {
        maps = await store.list()
        loaded = true
    }

    /// The maps in memory, read from disk once if nothing has yet. A turn uses this instead of decoding every file again.
    func current() async -> [AppMap] {
        if !loaded { await reload() }
        return maps
    }

    /// Makes or remakes the CLI of the app at `appURL`. A second call for the same app joins the one in flight.
    func connect(at appURL: URL) async throws -> AppMap {
        guard let id = AppProbe.info(of: appURL)?.bundleID else { throw AppsError.notInstalled(appURL.path) }
        if let task = running[id] {
            // The pane's Cancel stops the shared task, but a chat joining it is not cancelled and gets an ordinary failure.
            do { return try await task.value.map } catch is CancellationError where !Task.isCancelled { throw AppsError.failed("Cancelled in Connections") }
        }
        phases[id] = .probing
        let task = Task { [build, store] in
            let result = try await build(appURL) { [weak self] in self?.phases[id] = $0 }
            try Task.checkCancellation()
            var map = result.map
            if let earlier = await store.map(for: id) { map.keepOff(earlier.off) }
            try Task.checkCancellation()
            let saved = try await store.publish(map)
            return (map: saved, issues: result.issues)
        }
        running[id] = task
        defer { running[id] = nil }
        do {
            let made = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            await reload()
            phases[id] = .done(commands: made.map.commands.count, issues: made.issues)
            return made.map
        } catch {
            phases[id] = error is CancellationError ? nil : .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            throw error
        }
    }

    func cancel(bundleID: String) { running[bundleID]?.cancel() }

    func disconnect(bundleID: String) async throws {
        // Waiting out the task means it cannot install after the removal.
        if let task = running[bundleID] { task.cancel(); _ = await task.result }
        try await store.remove(bundleID: bundleID)
        phases[bundleID] = nil
        await reload()
    }

    func setCommand(_ command: String, enabled: Bool, bundleID: String) async throws {
        try await store.setEnabled(bundleID: bundleID, command: command, enabled)
        await reload()
    }

    /// What the current CLI of the app changed against the version before it; nil when no earlier version is kept.
    func changes(bundleID: String) async -> AppMapDiff? {
        guard let current = maps.first(where: { $0.bundleID == bundleID }), let earlier = await store.previous(of: bundleID) else { return nil }
        return AppMapDiff(from: earlier, to: current)
    }

    /// Reads the apps folders and what each app offers, unless that was done less than `rescanAfter` ago. The work runs off the main thread, and an app whose bundle did not change keeps its earlier answer.
    func refreshInstalled(force: Bool = false) async {
        if !force, installed != nil, let scannedAt, Date.now.timeIntervalSince(scannedAt) < Self.rescanAfter { return }
        if let scan { return await scan.value }
        scanning = true
        let known = cache
        let task = Task {
            let found = await Task.detached(priority: .utility) { Self.survey(known: known) }.value
            cache = found.cache
            channels = found.channels
            installed = found.apps
            scannedAt = .now
        }
        scan = task
        await task.value
        scan = nil
        scanning = false
    }

    /// O(apps) plus the folder walk and one plist read per changed app.
    nonisolated private static func survey(known: [String: Cached]) -> (apps: [MacApp], channels: [String: AppChannels], cache: [String: Cached]) {
        let probe = AppProbe(), apps = MacApp.scan()
        // A new CLI link changes its folder's date, so apps are probed again then even when their bundle is the same.
        let pathStamp = AppProbe.defaultSearchDirs.map { (try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        var cache: [String: Cached] = [:], channels: [String: AppChannels] = [:]
        for app in apps {
            let url = URL(fileURLWithPath: app.path)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let entry = known[app.path].flatMap { $0.modified == modified && $0.pathStamp == pathStamp ? $0 : nil } ?? Cached(modified: modified, pathStamp: pathStamp, channels: probe.channels(of: url))
            cache[app.path] = entry
            channels[app.id] = entry.channels
        }
        return (apps, channels, cache)
    }
}

private extension AppMap {
    var off: Set<String> { Set(commands.filter { !$0.enabled }.map(\.name)) }

    /// A regenerated map starts with the commands the person turned off still off.
    mutating func keepOff(_ names: Set<String>) {
        for g in groups.indices { for c in groups[g].commands.indices where names.contains(groups[g].commands[c].name) { groups[g].commands[c].enabled = false } }
    }
}

/// What the Apps pane lists for a search: connected apps, then the others with those Rick can build on first.
struct AppsListing: Equatable {
    var connected: [AppMap]
    var available: [MacApp]

    /// O(n log n) in the apps. Order within each group is by name, as `apps` and `maps` come sorted.
    init(apps: [MacApp], maps: [AppMap], channels: [String: AppChannels], query: String) {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        func matches(_ name: String, _ id: String) -> Bool { wanted.isEmpty || name.localizedStandardContains(wanted) || id.localizedStandardContains(wanted) }
        connected = maps.filter { matches($0.appName, $0.bundleID) }
        let have = Set(maps.map(\.bundleID))
        func rank(_ app: MacApp) -> Int { channels[app.id].map { $0.canGenerate ? 0 : 2 } ?? 1 }
        available = apps.enumerated().filter { !have.contains($0.element.id) && matches($0.element.name, $0.element.id) }
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
}

extension AppChannels {
    /// The ways in, in words: "AppleScript, URL scheme, command-line tool". Empty when there are none.
    var caption: String {
        var parts: [String] = []
        if scriptable { parts.append(String(localized: "AppleScript", comment: "Way Rick can control an app")) }
        if !urlSchemes.isEmpty { parts.append(String(localized: "URL scheme", comment: "Way Rick can control an app")) }
        if !bundledCLIs.isEmpty || !pathLinks.isEmpty { parts.append(String(localized: "command-line tool", comment: "Way Rick can control an app")) }
        return parts.formatted(.list(type: .and, width: .narrow))
    }
}

extension RickCore {
    /// Makes the CLI of the app at `appURL` with the model the person chose, and saves it. The Apps pane and the `app` tool both call this.
    func connectApp(at appURL: URL) async throws -> AppMap { try await appConnector.connect(at: appURL) }

    func disconnectApp(bundleID: String) async throws { try await appConnector.disconnect(bundleID: bundleID) }

    func setAppCommandEnabled(_ command: String, enabled: Bool, bundleID: String) async throws {
        try await appConnector.setCommand(command, enabled: enabled, bundleID: bundleID)
    }

    /// Probe, then one model round (and at most one repair round), then the checks. The prompt holds an app's scripting dictionary and bundled `--help` text, never the person's data,
    /// and it travels only where chat does: the selected model and its consent decide where it goes.
    func designAppCLI(at appURL: URL, progress: @MainActor @Sendable (AppConnectPhase) -> Void) async throws -> AppMapValidation {
        progress(.probing)
        let report = try await AppProbe.cached(ttl: 60).probe(appURL)
        let window = await primaryWindow(local: deferredModel().backend, localSeesImages: false)
        // About three characters a token, leaving room for the rules and the reply.
        let chars = min(30_000, max(3_000, (window - 3_000) * 3))
        return try await AppMapGenerator().generate(report: report, appURL: appURL, maxChars: chars) { [self] prompt in
            await progress(.designing)
            let reply = try await askModel(prompt)
            await progress(.checking)
            return reply
        }
    }

    private func askModel(_ prompt: String) async throws -> String {
        // A map of 20 or more AppleScript commands overflows a few thousand tokens. An on-device model clamps this to what its window leaves.
        let request = ModelRequest(system: "You are a careful tool designer. Reply with the JSON object only.", messages: [.user(prompt)], maxTokens: ModelRouter.cloudReplyTokens)
        let route = await routed(request, local: deferredModel().backend) { FoundationChatModel(backend: $0) }
        var text = ""
        defer { Task { await route.model.finished() } }
        for try await event in route.model.stream(route.request) { if case .textSnapshot(let snapshot) = event { text = snapshot } }
        return text
    }
}
