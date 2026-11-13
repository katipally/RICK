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

    private static let roots = ["/Applications", "/System/Applications", "/System/Library/CoreServices", NSHomeDirectory() + "/Applications"]
    /// Apps in folders deeper than this, such as inside another app's bundle or a vendor's tree, are left out.
    private static let maxDepth = 3

    /// Every app in the standard folders, once per bundle ID and sorted by name. Walks each folder to `maxDepth` without entering an app; O(files) plus the sort. Slow on a big disk, so call it off the main thread.
    public static func scan() -> [MacApp] {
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

/// One scan shared by every caller, kept for `lifetime` so repeated discovery in a turn walks the disk once.
public final class InstalledAppsCache: Sendable {
    private struct State { var apps: [MacApp] = [], at: Date? }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let lifetime: TimeInterval
    private let scan: @Sendable () -> [MacApp]

    public init(lifetime: TimeInterval = 300, scan: @escaping @Sendable () -> [MacApp] = MacApp.scan) { self.lifetime = lifetime; self.scan = scan }

    public func apps() async -> [MacApp] {
        let cached = state.withLock { s in s.at.map { Date().timeIntervalSince($0) < lifetime } == true ? s.apps : nil }
        if let cached { return cached }
        let scan = scan
        let fresh = await Task.detached(priority: .utility) { scan() }.value
        state.withLock { $0 = State(apps: fresh, at: Date()) }
        return fresh
    }
}
