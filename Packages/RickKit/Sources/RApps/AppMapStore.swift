import AppKit
import Foundation

/// The generated app CLIs under `~/.rick/apps`, one `<bundle id>.json` each.
public actor AppMapStore {
    public static let maxMapBytes = 256 * 1024, maxMaps = 300, keptVersions = 3
    public nonisolated let directory: URL
    private let defaults: [String: AppMap]
    private let isInstalled: @Sendable (String) -> Bool
    private var cached: (stamp: [String: Date], own: [AppMap])?

    /// `defaults` apply until the user has their own map for that bundle id (an unpinned one keeps following them), and only while `isInstalled` says the app is there.
    public init(directory: URL, defaults: [AppMap] = [], isInstalled: @escaping @Sendable (String) -> Bool = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }) {
        self.directory = directory; self.isInstalled = isInstalled
        self.defaults = Dictionary(defaults.map { ($0.bundleID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The maps shipped in the package, decoded once. A file that does not decode or is misnamed is skipped.
    public static let bundled: [AppMap] = {
        let folder = Bundle.module.resourceURL?.appendingPathComponent("AppMaps")
        let files = folder.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { try? read($0) }
    }()

    /// Every readable map plus the installed defaults the user has not replaced, sorted by app name then bundle id. Unreadable or oversized files are skipped.
    /// The decoded own maps are cached against each file's modification date (plus the folder's, which catches a rename): O(F) stats and no decoding while nothing changed, O(F) decodes after.
    /// Cost of that choice: an edit that lands in the same timestamp tick as the last read is missed; this store's own writes drop the cache.
    public func list() -> [AppMap] {
        let files = ownFiles().sorted { $0.path < $1.path }.prefix(Self.maxMaps)
        var stamp = [String: Date]()
        for url in files { stamp[url.lastPathComponent] = Self.modified(url) }
        stamp[""] = Self.modified(directory)
        let own: [AppMap]
        if let cached, cached.stamp == stamp { own = cached.own } else {
            let shipped = defaults.mapValues(\.generatedAt)
            own = files.compactMap { try? Self.read($0, shippedDates: shipped) }
            cached = (stamp, own)
        }
        let owned = Set(own.map(\.bundleID))
        return (own.map { following($0) } + defaults.values.filter { !owned.contains($0.bundleID) && isInstalled($0.bundleID) })
            .sorted { ($0.appName.lowercased(), $0.bundleID) < ($1.appName.lowercased(), $1.bundleID) }
    }

    public func map(for bundleID: String) -> AppMap? {
        guard Self.safe(bundleID) else { return nil }
        return (try? Self.read(file(bundleID), shippedDates: defaults.mapValues(\.generatedAt))).map { following($0) } ?? defaults[bundleID].flatMap { isInstalled(bundleID) ? $0 : nil }
    }

    /// An unpinned map is the shipped one with the person's command switches kept. O(commands).
    private func following(_ own: AppMap) -> AppMap {
        guard !own.pinned, var shipped = defaults[own.bundleID] else { return own }
        let enabled = Dictionary(own.commands.map { ($0.name, $0.enabled) }, uniquingKeysWith: { first, _ in first })
        for g in shipped.groups.indices {
            for c in shipped.groups[g].commands.indices { if let on = enabled[shipped.groups[g].commands[c].name] { shipped.groups[g].commands[c].enabled = on } }
        }
        shipped.pinned = false
        return shipped
    }

    /// Finds a map by bundle id, then app name, then kebab-case app name, ignoring case: what `rick app <app>` receives. `id:<bundle id>` matches only a bundle id.
    /// Throws `AppsError.ambiguous` when a name or slug fits several apps, so a command never lands on the wrong one.
    public func find(_ query: String) throws -> AppMap? {
        let maps = list(), lower = query.lowercased(), wanted = Self.slug(query)
        let byID = { (id: String) in maps.first { $0.bundleID.lowercased() == id } }
        if lower.hasPrefix("id:") { return byID(String(lower.dropFirst(3))) }
        if let hit = byID(lower) { return hit }
        for hits in [maps.filter { $0.appName.lowercased() == lower }, wanted.isEmpty ? [] : maps.filter { Self.slug($0.appName) == wanted }] {
            if hits.count > 1 { throw AppsError.ambiguous(query, hits.map(\.bundleID)) }
            if let hit = hits.first { return hit }
        }
        return nil
    }

    /// Replaces any earlier map for the same app. Atomic and owner-only.
    public func install(_ map: AppMap) throws {
        guard Self.safe(map.bundleID) else { throw AppsError.invalidMap("bundle id is not a safe file name") }
        guard map.schemaVersion == AppMap.currentSchema else { throw AppsError.invalidMap("unsupported schema version \(map.schemaVersion)") }
        guard !map.commands.isEmpty else { throw AppsError.invalidMap("it has no commands") }
        let data = try map.json()
        guard data.count <= Self.maxMapBytes else { throw AppsError.invalidMap("it is larger than \(Self.maxMapBytes / 1024) KB") }
        if !FileManager.default.fileExists(atPath: file(map.bundleID).path), ownFiles().count >= Self.maxMaps { throw AppsError.invalidMap("at most \(Self.maxMaps) apps can have a CLI") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = file(map.bundleID)
        cached = nil
        try data.write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    /// Saves `map` as the next version of its app's CLI. The map it replaces, the person's own or the bundled one, is kept under `versions/` for View changes, the newest `keptVersions` of them.
    /// Returns the map as saved, with its version. O(files in `versions/`).
    @discardableResult public func publish(_ map: AppMap) throws -> AppMap {
        var map = map
        let old = self.map(for: map.bundleID)
        if let old { map.version = old.version + 1 }
        try install(map)
        guard let old else { return map }
        let folder = directory.appendingPathComponent("versions", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = folder.appendingPathComponent("\(old.bundleID).v\(old.version).json")
        try old.json().write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        for stale in versions(of: map.bundleID).dropFirst(Self.keptVersions) { try? FileManager.default.removeItem(at: stale.url) }
        return map
    }

    /// The newest kept version older than the current map, or nil when there is none.
    public func previous(of bundleID: String) -> AppMap? {
        guard Self.safe(bundleID), let current = map(for: bundleID) else { return nil }
        return versions(of: bundleID).first { $0.version < current.version }.flatMap { try? AppMap.decode(Data(contentsOf: $0.url)) }
    }

    /// The kept versions of one app, newest first. O(files in `versions/`).
    private func versions(of bundleID: String) -> [(version: Int, url: URL)] {
        let folder = directory.appendingPathComponent("versions", isDirectory: true), prefix = bundleID + ".v"
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", name.hasPrefix(prefix), let version = Int(name.dropFirst(prefix.count)) else { return nil }
            return (version, url)
        }.sorted { $0.version > $1.version }
    }

    /// Removes the person's map for the app and its kept versions; a bundled map applies again.
    public func remove(bundleID: String) throws {
        guard Self.safe(bundleID) else { return }
        for kept in versions(of: bundleID) { try FileManager.default.removeItem(at: kept.url) }
        guard FileManager.default.fileExists(atPath: file(bundleID).path) else { return }
        cached = nil
        try FileManager.default.removeItem(at: file(bundleID))
    }

    public func setEnabled(bundleID: String, command: String, _ enabled: Bool) throws {
        guard var map = map(for: bundleID) else { throw AppsError.notFound(bundleID) }
        var found = false
        for g in map.groups.indices { for c in map.groups[g].commands.indices where map.groups[g].commands[c].name == command { map.groups[g].commands[c].enabled = enabled; found = true } }
        guard found else { throw AppsError.notFound(command) }
        map.pinned = map.pinned && FileManager.default.fileExists(atPath: file(bundleID).path)
        try install(map)
    }

    /// `attributesOfItem`, not a URL: a URL keeps the resource values it read first and would not see another process's write.
    private static func modified(_ url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
    }

    private func ownFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
    }

    private func file(_ bundleID: String) -> URL { directory.appendingPathComponent(bundleID + ".json") }

    private static func read(_ url: URL, shippedDates: [String: Date] = [:]) throws -> AppMap {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxMapBytes else { throw AppsError.invalidMap("file too large") }
        let map = try AppMap.decode(Data(contentsOf: url), shippedDates: shippedDates)
        guard map.schemaVersion == AppMap.currentSchema, url.lastPathComponent == map.bundleID + ".json" else { throw AppsError.invalidMap("unsupported or misnamed map") }
        return map
    }

    static func safe(_ bundleID: String) -> Bool { bundleID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\-]{0,127}/) != nil && !bundleID.contains("..") }
    static func slug(_ text: String) -> String { text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: "-") }
}

/// Text renderings of maps, shared by the agent tool and `rick app ... --help`.
public enum AppMapText {
    /// The installed apps for the system prompt. Depends only on the maps and `budget` (characters), never on the turn, so the cached prefix holds.
    /// Sorted by app name; apps with no enabled command are left out; whatever does not fit becomes a `+N more` note. O(n log n).
    public static func index(of maps: [AppMap], budget: Int = 2_000) -> String {
        let usable = maps.filter { $0.commands.contains(where: \.enabled) }.sorted { ($0.appName.lowercased(), $0.bundleID) < ($1.appName.lowercased(), $1.bundleID) }
        var lines: [String] = [], used = 0
        for map in usable {
            let groups = map.groups.filter { $0.commands.contains(where: \.enabled) }.map(\.name).joined(separator: ", ")
            let when = map.useWhen.prefix(3).joined(separator: "; ")
            let line = "\(map.appName) (\(map.bundleID)): \(map.summary.oneLine.clipped(100))" + (when.isEmpty ? "" : " Use for: \(when.clipped(120)).") + " Groups: \(groups)"
            guard used + line.count + 1 <= budget else { continue }
            lines.append(line); used += line.count + 1
        }
        guard !lines.isEmpty else { return "" }
        return "App CLIs (typed commands for installed apps; try before driving the UI):\n" + lines.joined(separator: "\n")
            + (lines.count < usable.count ? "\n+\(usable.count - lines.count) more apps." : "")
    }

    /// CLI-help style text: the whole map, or one command when `command` is given. Disabled commands are marked, not hidden.
    public static func help(for map: AppMap, command name: String? = nil) -> String {
        let app = AppMapStore.slug(map.appName)
        if let name {
            guard let command = map.command(named: name) else { return "No command \(name) in \(map.appName).\n" + help(for: map) }
            let usage = command.args.map { arg in arg.required ? "--\(arg.name) <\(typeLabel(arg))>" : "[--\(arg.name) <\(typeLabel(arg))>]" }.joined(separator: " ")
            var lines = ["rick app \(app) \(command.name)" + (usage.isEmpty ? "" : " " + usage), "", command.summary, "", "risk: \(command.risk.rawValue)" + (command.enabled ? "" : " (turned off)")]
            if !command.args.isEmpty {
                lines += ["", "Options:"] + command.args.map { "  --\($0.name) <\(typeLabel($0))>  " + ($0.required ? "(required) " : "") + $0.summary }
            }
            return lines.joined(separator: "\n")
        }
        var lines = ["\(map.appName) (\(map.bundleID))" + (map.appVersion.isEmpty ? "" : " \(map.appVersion)"), map.summary, "", "Usage: rick app \(app) <command> [--option value ...]", "       rick app \(app) <command> --help"]
        for group in map.groups {
            lines += ["", "\(group.name)" + (group.summary.isEmpty ? "" : ": \(group.summary)")]
            let width = (group.commands.map(\.name.count).max() ?? 0) + 2
            lines += group.commands.map { "  " + $0.name.padding(toLength: width, withPad: " ", startingAt: 0) + $0.summary + ($0.risk == .read ? "" : " [\($0.risk.rawValue)]") + ($0.enabled ? "" : " (off)") }
        }
        return lines.joined(separator: "\n")
    }

    private static func typeLabel(_ arg: AppArg) -> String { arg.type == .enumeration ? arg.choices.joined(separator: "|") : arg.type.rawValue }
}
