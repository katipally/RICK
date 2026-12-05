import Foundation

/// Copies of Rick's data, one folder each in `~/.rick/backups`, named `yyyyMMdd-HHmmss-<reason>`: the database, `settings.json`, the memory folder, and the usage and spending counts.
/// API keys live in the Keychain and are never copied. A copy is written into a `.partial` folder and renamed once whole, so an interrupted one is never listed or restored.
public enum Backup {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let name: String
        public let date: Date
        /// `daily`, `manual`, `before-restore` or `format-<old version>`.
        public let reason: String
        public var id: String { name }
    }

    public static let daily = "daily", manual = "manual", beforeRestore = "before-restore"
    /// Daily copies beyond this many are removed, oldest first. Every other copy stays.
    public static let keptDaily = 7
    /// A daily copy is due once the newest copy is this far from now.
    public static let interval: TimeInterval = 86_400
    static let pendingName = "restore-pending"
    private static let partialSuffix = ".partial"
    private static let stagedSuffix = ".restoring"

    /// What a copy holds besides the database: its name in the copy, and where it lives in `home`.
    private static func files(_ home: RickHome) -> [(name: String, url: URL)] {
        [("settings.json", home.settings), ("memory", home.memory), ("usage.json", home.usage), ("spend.json", home.spend)]
    }

    /// Copies `home` into a new backup. `copyDatabase` writes a consistent copy of the database to the URL it is given. A failure, such as a full disk, throws and leaves no copy behind.
    /// O(size of the data). Blocks: run it off the main actor, one at a time.
    @discardableResult
    public static func make(_ home: RickHome, reason: String, now: Date = .now, copyDatabase: (URL) throws -> Void) throws -> Entry {
        let fm = FileManager.default
        try fm.createDirectory(at: home.backups, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for leftover in try fm.contentsOfDirectory(atPath: home.backups.path) where leftover.hasSuffix(partialSuffix) {
            try? fm.removeItem(at: home.backups.appendingPathComponent(leftover))
        }
        let formatter = stampFormatter()
        var at = now
        while fm.fileExists(atPath: home.backups.appendingPathComponent(formatter.string(from: at) + "-" + reason).path) { at += 1 }
        let name = formatter.string(from: at) + "-" + reason
        let partial = home.backups.appendingPathComponent(name + partialSuffix, isDirectory: true)
        try fm.createDirectory(at: partial, withIntermediateDirectories: false)
        do {
            if fm.fileExists(atPath: home.database.path) { try copyDatabase(partial.appendingPathComponent(RickHome.databaseName)) }
            for file in files(home) where fm.fileExists(atPath: file.url.path) { try fm.copyItem(at: file.url, to: partial.appendingPathComponent(file.name)) }
            try fm.moveItem(at: partial, to: home.backups.appendingPathComponent(name, isDirectory: true))
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        if reason == daily { prune(home) }
        return Entry(name: name, date: at, reason: reason)
    }

    /// Every whole backup, newest first. O(n log n) for n folders.
    public static func list(_ home: RickHome) -> [Entry] {
        let formatter = stampFormatter()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.backups.path)) ?? []
        return names.compactMap { name -> Entry? in
            guard !name.hasSuffix(partialSuffix), name.dropFirst(15).first == "-", name.count > 16, let date = formatter.date(from: String(name.prefix(15))) else { return nil }
            return Entry(name: name, date: date, reason: String(name.dropFirst(16)))
        }
        .sorted { ($0.date, $0.name) > ($1.date, $1.name) }
    }

    /// Whether a daily copy is due: there is none yet, or the newest is `interval` or more from now in either direction, so a clock set back does not stop them.
    public static func isDue(_ home: RickHome, now: Date = .now) -> Bool {
        list(home).first.map { abs(now.timeIntervalSince($0.date)) >= interval } ?? true
    }

    /// Marks the backup `name` to be put back at the next launch, before anything opens the data.
    public static func requestRestore(_ home: RickHome, name: String) throws {
        guard list(home).contains(where: { $0.name == name }) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: home.backups.appendingPathComponent(name).path]) }
        try name.write(to: home.root.appendingPathComponent(pendingName), atomically: true, encoding: .utf8)
    }

    /// Puts back the backup `requestRestore` marked. What is there now is backed up first (`before-restore`), every part of the chosen copy is staged next to its place,
    /// and only then does each staged part replace the current one, so a full disk stops the restore before anything changed. A part the copy lacks stays as it is.
    /// The mark goes when this returns or throws, so a broken copy is not retried at every launch; a crash part way keeps it, and the next launch starts over.
    /// Returns the name restored, or nil when none was marked. Run it before the database opens. O(size of the current data plus the copy).
    @discardableResult
    public static func restorePending(_ home: RickHome, copyDatabase: (URL) throws -> Void) throws -> String? {
        let fm = FileManager.default
        let marker = home.root.appendingPathComponent(pendingName)
        guard let name = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        defer { try? fm.removeItem(at: marker) }
        let source = home.backups.appendingPathComponent(name, isDirectory: true)
        guard list(home).contains(where: { $0.name == name }) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: source.path]) }
        try make(home, reason: beforeRestore, copyDatabase: copyDatabase)
        let parts = ([(name: RickHome.databaseName, url: home.database)] + files(home)).filter { fm.fileExists(atPath: source.appendingPathComponent($0.name).path) }
        let staged = parts.map { URL(fileURLWithPath: $0.url.path + stagedSuffix) }
        do {
            for (part, stage) in zip(parts, staged) {
                try? fm.removeItem(at: stage)
                try fm.createDirectory(at: stage.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source.appendingPathComponent(part.name), to: stage)
            }
        } catch {
            for stage in staged { try? fm.removeItem(at: stage) }
            throw error
        }
        for (part, stage) in zip(parts, staged) {
            // The journal files belong to the database being replaced; left beside the restored file, SQLite would replay them into it.
            let replaced = part.url == home.database ? ["", "-wal", "-shm"].map { part.url.path + $0 } : [part.url.path]
            for path in replaced where fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
            try fm.moveItem(at: stage, to: part.url)
        }
        return name
    }

    /// Removes daily copies beyond the newest `keptDaily`. O(n log n).
    private static func prune(_ home: RickHome) {
        for old in list(home).filter({ $0.reason == daily }).dropFirst(keptDaily) {
            do { try FileManager.default.removeItem(at: home.backups.appendingPathComponent(old.name)) }
            catch { RickLog.error("Could not remove the old daily backup \(old.name): \(error.localizedDescription)") }
        }
    }

    private static func stampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }
}
