import Contacts
import EventKit
import Foundation
import os
import RChat
import RComputer
import RToolsCore

public struct InstalledApp: Sendable, Equatable {
    public var name: String
    public var bundleID: String
    public var path: String
    public init(name: String, bundleID: String, path: String) { self.name = name; self.bundleID = bundleID; self.path = path }
}

/// What a probe round learned. A probe that did not finish is named in `unfinished`, so its absence is never read as "not installed".
public struct ProbeSnapshot: Sendable, Equatable {
    public struct Command: Sendable, Equatable { public var path: String; public var version: String? }
    public var apps: [InstalledApp] = []
    public var appsTruncated = false
    public var commands: [String: Command] = [:]
    public var grants: [Access: Grant] = [:]
    public var unfinished: Set<String> = []
    public init() {}
}

/// The only places probes touch the system. None of them runs anything on the user's behalf or can raise a permission prompt:
/// grants are read from status calls, commands are looked up and never run unless `process` is asked for a version, and apps are read from disk.
public struct SystemFacts: Sendable {
    /// Called off the main thread and expected to stop early when its task is cancelled.
    public var apps: @Sendable () -> (apps: [InstalledApp], truncated: Bool)
    public var command: @Sendable (String) -> String?
    public var grant: @Sendable (Access) -> Grant
    public var process: any ProcessRunning

    public init(apps: @escaping @Sendable () -> (apps: [InstalledApp], truncated: Bool), command: @escaping @Sendable (String) -> String?,
                grant: @escaping @Sendable (Access) -> Grant, process: any ProcessRunning) {
        self.apps = apps; self.command = command; self.grant = grant; self.process = process
    }

    public static let live = SystemFacts(apps: { AppScan.scan(roots: AppScan.liveRoots) }, command: { Commands.find($0, in: Commands.liveFolders) },
                                         grant: LiveGrants.status, process: LiveProcessRunner())
}

public enum AppScan {
    public static var liveRoots: [URL] {
        ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"].map { URL(fileURLWithPath: $0) }
            + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    }

    /// Apps in `roots`, and in one level of folders inside them, read from each bundle's Info.plist. Stops at `limit` or when cancelled,
    /// and says so, so a huge or slow disk gives a partial list instead of a stall. O(min(entries, limit)).
    public static func scan(roots: [URL], limit: Int = 5_000) -> (apps: [InstalledApp], truncated: Bool) {
        var found: [InstalledApp] = [], seen = Set<String>()
        func entries(_ folder: URL) -> [URL] { (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] }
        func add(_ url: URL) {
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
            let name = info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String ?? url.deletingPathExtension().lastPathComponent
            let id = info?["CFBundleIdentifier"] as? String ?? ""
            if seen.insert(id.isEmpty ? url.path : id).inserted { found.append(InstalledApp(name: name, bundleID: id, path: url.path)) }
        }
        for root in roots {
            for item in entries(root) {
                if Task.isCancelled || found.count >= limit { return (found, true) }
                if item.pathExtension == "app" { add(item) }
                else if (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    for inner in entries(item) where inner.pathExtension == "app" {
                        if Task.isCancelled || found.count >= limit { return (found, true) }
                        add(inner)
                    }
                }
            }
        }
        return (found, false)
    }
}

public enum Commands {
    /// GUI apps start with a short PATH, so the usual install folders are searched as well.
    public static var liveFolders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        return path + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].map { URL(fileURLWithPath: $0) }
            + [".local/bin", ".bun/bin", ".npm-global/bin", ".cargo/bin"].map { home.appendingPathComponent($0) }
    }

    /// Looks for an executable file by name without running it.
    public static func find(_ name: String, in folders: [URL]) -> String? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        return folders.lazy.map { $0.appendingPathComponent(name).path }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

enum LiveGrants {
    /// Status calls only: they report what the user already decided and never ask.
    static func status(_ access: Access) -> Grant {
        switch access {
        case .calendar: events(EKEventStore.authorizationStatus(for: .event))
        case .reminders: events(EKEventStore.authorizationStatus(for: .reminder))
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) { case .authorized: .granted; case .notDetermined: .notAsked; default: .denied }
        case .accessibility: ComputerPermissions.current.accessibility ? .granted : .denied
        case .screenRecording: ComputerPermissions.current.screenRecording ? .granted : .denied
        }
    }
    private static func events(_ status: EKAuthorizationStatus) -> Grant {
        switch status { case .fullAccess: .granted; case .notDetermined: .notAsked; default: .denied }
    }
}

/// Command line tools Rick can name, with whether asking one for its version is known to be harmless.
public struct KnownCommand: Sendable {
    public var name: String
    public var summary: String
    public var versioned: Bool
    public init(_ name: String, _ summary: String, versioned: Bool = true) { self.name = name; self.summary = summary; self.versioned = versioned }

    public static let standard = [
        KnownCommand("codex", "OpenAI Codex coding agent for the command line"),
        KnownCommand("claude", "Claude Code coding agent for the command line"),
        KnownCommand("git", "Version control for the files in a folder", versioned: false),
        KnownCommand("shortcuts", "Run the user's Shortcuts from the command line", versioned: false),
        KnownCommand("gh", "GitHub from the command line: issues, pull requests, releases"),
        KnownCommand("remindctl", "Apple Reminders from the command line", versioned: false),
        KnownCommand("imsg", "Messages from the command line", versioned: false)
    ]
}

/// Runs the probes with a deadline, shares one round between callers, and keeps the last answer for `ttl`.
public actor CapabilityProbes {
    private let facts: SystemFacts
    private let commands: [KnownCommand]
    private let ttl: Duration
    private let deadline: Duration
    private var cached: (snapshot: ProbeSnapshot, at: ContinuousClock.Instant)?
    private var running: Task<ProbeSnapshot, Never>?
    private let scan = OneAtATime<(apps: [InstalledApp], truncated: Bool)>()
    private let lookup = OneAtATime<[String: ProbeSnapshot.Command]>()

    public init(facts: SystemFacts = .live, commands: [KnownCommand] = KnownCommand.standard, ttl: Duration = .seconds(300), deadline: Duration = .seconds(3)) {
        self.facts = facts; self.commands = commands; self.ttl = ttl; self.deadline = deadline
    }

    /// The last snapshot, never waiting. A missing or stale one starts a round in the background for the next call.
    public func latest() -> ProbeSnapshot? {
        if cached.map({ .now - $0.at >= ttl }) ?? true, running == nil { start() }
        return cached?.snapshot
    }

    /// Runs a round now, or joins the one already running.
    public func refresh() async -> ProbeSnapshot { await (running ?? start()).value }

    @discardableResult private func start() -> Task<ProbeSnapshot, Never> {
        let task = Task { [facts, commands, deadline, scan, lookup] in await Self.probe(facts, commands, deadline: deadline, scan: scan, lookup: lookup) }
        running = task
        Task { let snapshot = await task.value; finish(snapshot) }
        return task
    }

    private func finish(_ snapshot: ProbeSnapshot) { cached = (snapshot, .now); running = nil }

    /// Every sub-probe races `deadline`; one that loses is cancelled and listed in `unfinished`. The two that read the disk run once at a time:
    /// a round that starts while an earlier run is still going joins it, so a stuck volume never piles up scans.
    private static func probe(_ facts: SystemFacts, _ commands: [KnownCommand], deadline: Duration, scan: OneAtATime<(apps: [InstalledApp], truncated: Bool)>,
                              lookup: OneAtATime<[String: ProbeSnapshot.Command]>) async -> ProbeSnapshot {
        async let apps = within(deadline) { await scan.run { facts.apps() } }
        async let found = within(deadline) { await lookup.run { await Self.look(facts, commands, deadline: deadline) } }
        async let grants = within(deadline) { Dictionary(uniqueKeysWithValues: Access.allCases.map { ($0, facts.grant($0)) }) }
        var snapshot = ProbeSnapshot()
        if let (list, truncated) = await apps { (snapshot.apps, snapshot.appsTruncated) = (list, truncated) } else { snapshot.unfinished.insert("apps") }
        if let found = await found { snapshot.commands = found } else { snapshot.unfinished.insert("commands") }
        if let grants = await grants { snapshot.grants = grants } else { snapshot.unfinished.insert("access") }
        return snapshot
    }

    private static func look(_ facts: SystemFacts, _ commands: [KnownCommand], deadline: Duration) async -> [String: ProbeSnapshot.Command] {
        await withTaskGroup(of: (String, ProbeSnapshot.Command)?.self) { group in
            for command in commands {
                guard let path = facts.command(command.name) else { continue }
                group.addTask {
                    // /usr/bin holds shims that open an install dialog when the developer tools are missing, so nothing there is ever run.
                    guard command.versioned, !path.hasPrefix("/usr/bin/") else { return (command.name, .init(path: path, version: nil)) }
                    let result = try? await facts.process.run(ProcessSpec(path, ["--version"], timeout: deadline, maxBytes: 512))
                    let line = result.flatMap { $0.status == 0 && !$0.timedOut ? $0.output.split(separator: "\n").first : nil }
                    return (command.name, .init(path: path, version: line.map { String($0.trimmingCharacters(in: .whitespaces).prefix(80)) }))
                }
            }
            var found: [String: ProbeSnapshot.Command] = [:]
            for await item in group { if let item { found[item.0] = item.1 } }
            return found
        }
    }

    /// `work`'s result, or nil when `limit` passes first, in which case `work` is cancelled. Returns at `limit` even if `work` never looks at
    /// cancellation: it keeps running on its own task and its late result is dropped. The caller resumes once, whichever side settles first.
    static func within<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let race = OSAllocatedUnfairLock(initialState: (settled: false, tasks: [Task<Void, Never>]()))
            let settle: @Sendable (T?) -> Void = { value in
                let tasks = race.withLock { state -> [Task<Void, Never>]? in
                    guard !state.settled else { return nil }
                    state.settled = true
                    return state.tasks
                }
                guard let tasks else { return }
                continuation.resume(returning: value)
                tasks.forEach { $0.cancel() }
            }
            let tasks = [Task.detached { settle(await work()) }, Task.detached { if (try? await Task.sleep(for: limit)) != nil { settle(nil) } }]
            if race.withLock({ $0.tasks = tasks; return $0.settled }) { tasks.forEach { $0.cancel() } }
        }
    }
}

/// Runs one piece of work at a time. A call made while a run is still going waits for that run's result instead of starting another,
/// and cancelling a waiting call cancels the run (work that ignores cancellation just keeps going until it ends).
final class OneAtATime<T: Sendable>: Sendable {
    private let current = OSAllocatedUnfairLock<Task<T, Never>?>(initialState: nil)

    func run(_ work: @escaping @Sendable () async -> T) async -> T {
        let task = current.withLock { running -> Task<T, Never> in
            if let running { return running }
            let task = Task.detached { [self] in
                let value = await work()
                self.current.withLock { $0 = nil }
                return value
            }
            running = task
            return task
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}
