import CoreServices
import Foundation
import os

public struct MacApp: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let path: String
    /// The last part of `LSApplicationCategoryType`, such as `productivity`; empty when the app declares none.
    public let category: String
    public var url: URL { URL(fileURLWithPath: path) }

    public init(id: String, name: String, path: String, category: String = "") {
        self.id = id; self.name = name; self.path = path; self.category = category
    }

    public static let defaultRoots = ["/Applications", "/System/Applications", "/System/Library/CoreServices", NSHomeDirectory() + "/Applications"]
    /// Apps in folders deeper than this, such as inside another app's bundle or a vendor's tree, are left out.
    private static let maxDepth = 3

    /// Every app in the standard folders, once per bundle ID and sorted by name. Walks each folder to `maxDepth` without entering an app; O(files) plus the sort. Slow on a big disk, so call it off the main thread.
    public static func scan() -> [MacApp] { scan(roots: defaultRoots) }

    static func scan(roots: [String]) -> [MacApp] {
        let manager = FileManager.default
        var found: [String: MacApp] = [:]
        for root in roots {
            guard let walk = manager.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in walk {
                if walk.level > maxDepth { walk.skipDescendants(); continue }
                guard url.pathExtension == "app" else { continue }
                walk.skipDescendants()
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, found[id] == nil,
                      bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true else { continue }
                let name = manager.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                let category = (bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String)?.split(separator: ".").last.map(String.init) ?? ""
                found[id] = MacApp(id: id, name: name, path: url.path, category: category)
            }
        }
        return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// The installed apps, scanned once and kept until something in the app folders changes, so a turn never walks the disk. `watch()` starts the folder watch and the first scan, after launch; a turn
/// that comes before it finds the scan already running and joins it. A change marks the list stale at once and starts the next scan in the background; a caller that arrives while the list is stale
/// waits for that scan, so an app installed a moment ago is never missing. A list older than `refreshAfter` is returned as it is and replaced in the background, which covers a folder the watch could not see.
public final class InstalledAppsCache: Sendable {
    private struct Scan { let seen: Int; let task: Task<[MacApp], Never> }
    private struct State {
        var apps: [MacApp]?
        /// The change count the list was scanned at; the list is current while it equals `changes`.
        var seen = -1
        var changes = 0
        var at = Date.distantPast
        var scanning: Scan?
        var watch: FolderWatch?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let refreshAfter: TimeInterval
    private let scan: @Sendable () -> [MacApp]

    public init(refreshAfter: TimeInterval = 3_600, scan: @escaping @Sendable () -> [MacApp] = MacApp.scan) { self.refreshAfter = refreshAfter; self.scan = scan }

    /// Watches `roots` (the standard app folders that exist) and scans now, off the caller's thread. Calling it again does nothing.
    public func watch(roots: [String] = MacApp.defaultRoots) {
        let watching = state.withLock { state -> Bool in
            guard state.watch == nil else { return false }
            state.watch = FolderWatch(paths: roots.filter { FileManager.default.fileExists(atPath: $0) }) { [weak self] in self?.invalidate() }
            return true
        }
        guard watching else { return }
        Task.detached(priority: .utility) { [self] in _ = await apps() }
    }

    /// Marks the list stale and starts the scan that replaces it.
    public func invalidate() {
        state.withLock { state in
            state.changes += 1
            if state.scanning?.seen != state.changes { state.scanning = begin(&state) }
        }
    }

    public func apps() async -> [MacApp] {
        let (current, running) = state.withLock { state -> ([MacApp]?, Task<[MacApp], Never>?) in
            let clean = state.seen == state.changes ? state.apps : nil
            let stale = Date.now.timeIntervalSince(state.at) > refreshAfter
            if clean != nil, !stale { return (clean, nil) }
            if let scanning = state.scanning, scanning.seen == state.changes { return (clean, scanning.task) }
            let scanning = begin(&state)
            state.scanning = scanning
            return (clean, scanning.task)
        }
        if let current { return current }
        return await running?.value ?? []
    }

    /// A scan of the folders as they are at this change count. Called with the lock held; the scan itself runs on its own thread.
    private func begin(_ state: inout State) -> Scan {
        let seen = state.changes, scan = scan
        return Scan(seen: seen, task: Task.detached(priority: .utility) { [weak self] in
            let fresh = scan()
            self?.finish(fresh, seen: seen)
            return fresh
        })
    }

    private func finish(_ fresh: [MacApp], seen: Int) {
        state.withLock { state in
            if seen >= state.seen { (state.apps, state.seen, state.at) = (fresh, seen, .now) }
            if state.scanning?.seen == seen { state.scanning = nil }
        }
    }
}

/// An FSEvents stream over folders, reporting once per second at most while anything under them changes, an app's own files included, since a copy still going into a bundle is a change too.
final class FolderWatch: @unchecked Sendable {
    private final class Box { let run: @Sendable () -> Void; init(_ run: @escaping @Sendable () -> Void) { self.run = run } }
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "rick.apps.watch", qos: .utility)

    init?(paths: [String], latency: TimeInterval = 1, onChange: @escaping @Sendable () -> Void) {
        guard !paths.isEmpty else { return nil }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passRetained(Box(onChange)).toOpaque(), retain: nil, release: { Unmanaged<Box>.fromOpaque($0!).release() }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in Unmanaged<Box>.fromOpaque(info!).takeUnretainedValue().run() }
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else { FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); return nil }
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
