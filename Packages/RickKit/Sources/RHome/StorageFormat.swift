import Foundation

/// The version of what Rick keeps in `~/.rick`. A folder written by an older version is backed up once, at launch, before anything opens it.
/// The database migrations and the tolerant settings decode then carry the data forward, so nothing is deleted.
public enum StorageFormat {
    public static let current = 2
    private static let markerName = "format"

    /// Backs up a folder older than `version` with `backup`, given the reason `format-<old version>`, then marks it. A folder with nothing of Rick's in it is only marked.
    /// A backup that throws leaves the folder unmarked and untouched, so the next launch tries again. Returns the reason backed up under, or nil. Run it before the database opens.
    @discardableResult
    public static func upgrade(_ home: RickHome, version: Int = current, backup: (String) throws -> Void) throws -> String? {
        let marker = home.root.appendingPathComponent(markerName)
        let found = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        guard found < version else { return nil }
        let fm = FileManager.default
        let reason = [home.database, home.settings].contains { fm.fileExists(atPath: $0.path) } ? "format-\(found)" : nil
        if let reason { try backup(reason) }
        try fm.createDirectory(at: home.root, withIntermediateDirectories: true)
        try String(version).write(to: marker, atomically: true, encoding: .utf8)
        return reason
    }
}
