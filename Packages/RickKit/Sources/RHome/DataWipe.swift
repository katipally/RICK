import Foundation

/// Deletes everything Rick keeps on this Mac: the contents of the home folder and, when given, the old database in `Application Support/Rick`
/// that a later launch would otherwise copy back. Close the database and stop writers first; this only touches files.
public enum DataWipe {
    public struct Report: Sendable, Equatable {
        /// Names directly under the home folder that were deleted.
        public var removed: [String] = []
        /// What could not be deleted, with the reason.
        public var failures: [String] = []
        public var isComplete: Bool { failures.isEmpty }
        public init() {}
    }

    public enum Refusal: Error, LocalizedError, Equatable {
        case unsafeFolder(String)
        public var errorDescription: String? {
            switch self {
            case .unsafeFolder(let path): "\(path) is not a folder Rick will empty: it holds a location that is not Rick's own, or it does not look like Rick's data folder."
            }
        }
    }

    /// Files of the pre-`~/.rick` database that the one-time migration copies from.
    static let legacyFiles = [RickHome.databaseName, RickHome.databaseName + "-wal", RickHome.databaseName + "-shm"]

    /// Throws `Refusal` when `erase` would not run, so a caller can find out before it stops anything.
    public static func validate(_ home: RickHome, userHome: URL = .homeDirectory) throws {
        _ = try contents(of: home, userHome: userHome)
    }

    /// Deletes each direct child of the home folder, keeping the folder itself. A symbolic link, at the top or deeper, is unlinked and never followed,
    /// so nothing it points to is touched. Refuses a folder that is, or contains, the user's home folder or the volume root, and a non-empty folder
    /// without Rick's database or `settings.json` in it, so a `RICK_HOME` pointed at the wrong place deletes nothing. O(files deleted).
    /// Keeps going past a file it cannot delete and lists it in the report.
    public static func erase(_ home: RickHome, legacy: URL? = nil, userHome: URL = .homeDirectory) throws -> Report {
        let (root, names) = try contents(of: home, userHome: userHome)
        var report = Report()
        for name in names { remove(root.appendingPathComponent(name), named: name, into: &report) }
        if let legacy {
            let folder = legacy.resolvingSymlinksInPath()
            for name in legacyFiles where (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)) != nil {
                remove(folder.appendingPathComponent(name), named: name, into: &report, legacy: true)
            }
        }
        return report
    }

    private static func contents(of home: RickHome, userHome: URL) throws -> (root: URL, names: [String]) {
        let root = home.root.resolvingSymlinksInPath()
        let path = root.path
        // Lowercased because the volume may ignore case; on a case-sensitive one this only ever refuses more.
        let personal = userHome.resolvingSymlinksInPath().path.lowercased()
        let folded = path.lowercased()
        guard root.pathComponents.count >= 3, folded != personal, !personal.hasPrefix(folded + "/") else { throw Refusal.unsafeFolder(path) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        let resolved = RickHome(root: root)
        let isRicks = [resolved.database, resolved.settings].contains { FileManager.default.fileExists(atPath: $0.path) }
        guard names.isEmpty || isRicks else { throw Refusal.unsafeFolder(path) }
        return (root, names)
    }

    /// `removeItem` unlinks a symbolic link itself and does not descend into one, which is what keeps this inside the folder.
    private static func remove(_ url: URL, named name: String, into report: inout Report, legacy: Bool = false) {
        do {
            try FileManager.default.removeItem(at: url)
            report.removed.append(legacy ? "Application Support/Rick/" + name : name)
        } catch {
            report.failures.append("\(name): \(error.localizedDescription)")
        }
    }
}
