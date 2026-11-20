import Foundation

/// The version of what Rick keeps in `settings.json` and the chat and task database. A folder written by an older version is cleared once, at launch, before anything opens it:
/// the model selection changed what a setting and a stored turn mean, and nothing is converted.
public enum StorageFormat {
    public static let current = 2
    private static let markerName = "format"

    /// Deletes the settings, the database with its chats and tasks, the chat mirror, saved attachments and long-job notes of a folder older than `version`, then records it.
    /// A folder with nothing of Rick's in it is only marked. Memory, skills, MCP servers, app maps, meetings, models and the Keychain stay. Returns the names deleted.
    /// `legacy` is the pre-`~/.rick` database folder, whose copy a later launch would bring back. Run it before the database opens. O(files deleted).
    @discardableResult
    public static func upgrade(_ home: RickHome, legacy: URL = RickHome.legacyDirectory, version: Int = current) throws -> [String] {
        let marker = home.root.appendingPathComponent(markerName)
        if let text = try? String(contentsOf: marker, encoding: .utf8), (Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) >= version { return [] }
        let fm = FileManager.default
        var removed: [String] = []
        let database = [home.database.path] + ["-wal", "-shm"].map { home.database.path + $0 }
        let old = legacy.appendingPathComponent(RickHome.databaseName).path
        let targets = [home.settings.path] + database + [home.history.path, home.attachments.path, home.jobs.path] + [old, old + "-wal", old + "-shm"]
        for path in targets where fm.fileExists(atPath: path) {
            try fm.removeItem(atPath: path)
            removed.append(path)
        }
        try fm.createDirectory(at: home.root, withIntermediateDirectories: true)
        try String(version).write(to: marker, atomically: true, encoding: .utf8)
        return removed
    }
}
