import Foundation
import GRDB
import RHome

/// What one cursor pass over another app's rows produced. An unreadable row is logged and left out of `items`, but still counts in `scanned` and moves `lastID`, so an indexer's cursor passes it instead of retrying it forever.
struct SourceScan<Item: Sendable>: Sendable {
    var items: [Item] = []
    var scanned = 0
    var lastID: Int64?

    /// Another app's database may hold NULLs or values its schema never promised, so each row is decoded with a throwing read. O(rows).
    init(_ cursor: RowCursor, _ what: String, _ map: (Row) throws -> Item) throws {
        while let row = try cursor.next() {
            scanned += 1
            lastID = row["id"] as Int64?
            do { items.append(try map(row)) } catch { RickLog.error("Skipped unreadable \(what) \(lastID ?? 0): \(error.localizedDescription)") }
        }
    }
}

extension Row {
    /// Maps a row, or logs and returns nil when it no longer decodes, so one bad row cannot fail a whole list.
    func readable<T>(_ what: String, _ map: (Row) throws -> T) -> T? {
        do { return try map(self) } catch { RickLog.error("Skipped unreadable \(what): \(error.localizedDescription)"); return nil }
    }
}

/// Reads databases that belong to other apps without ever writing beside them.
enum SQLiteAccess {
    /// Seconds from 1970 to 2001, which Safari and Messages count from.
    static let cocoaEpoch: Int64 = 978_307_200
    /// Seconds from 1601 to 1970, which Chromium counts from, in microseconds.
    static let webkitEpoch: Int64 = 11_644_473_600

    /// Opens a write-ahead-log database in place, read-only: a reader never blocks the app that owns it, as Messages and Mail are.
    static func readOnly(_ url: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.qos = .utility
        return try DatabaseQueue(path: url.path, configuration: configuration)
    }

    static let copyPrefix = "rick-source-"
    /// Where copies are made. The system temporary folder can hold tens of thousands of other apps' entries, and listing it cost 1.5 s cold at every launch, so ours sit in a folder of their own.
    static let copyFolder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-source-copies", isDirectory: true)
    /// A copy takes seconds, so one this old was left by a process that was killed mid-copy.
    static let staleCopyAge: TimeInterval = 3600

    /// Removes copy folders that a killed process left in `directory`: ours, named with `copyPrefix`, and untouched for `age`. O(entries in the folder).
    static func sweepStaleCopies(in directory: URL = copyFolder, olderThan age: TimeInterval = staleCopyAge, now: Date = .now) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(copyPrefix) {
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path), attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let modified = attributes[.modificationDate] as? Date, now.timeIntervalSince(modified) > age else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// Reads a private copy of a database its app keeps locked, as the browsers do, with its journal files, and removes the copy afterwards. Costs one file copy.
    static func copied<T>(_ url: URL, _ read: (Database) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: copyFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = copyFolder.appendingPathComponent(copyPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("db")
        try FileManager.default.copyItem(at: url, to: copy)
        for suffix in ["-wal", "-shm"] {
            let journal = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: journal.path) { try? FileManager.default.copyItem(at: journal, to: URL(fileURLWithPath: copy.path + suffix)) }
        }
        return try DatabaseQueue(path: copy.path).read(read)
    }

    enum Access { case readable, needsPermission, missing }

    /// Readable, refused, or not there. A protected folder hides its files from a process without Full Disk Access, so a file that cannot be found beside a parent
    /// that cannot be listed counts as refused, and only a file missing from a parent that can be listed is truly missing.
    static func access(_ file: URL) -> Access {
        if canRead(file) { return .readable }
        let parent = file.deletingLastPathComponent().path
        if (try? FileManager.default.contentsOfDirectory(atPath: parent)) != nil { return .missing }
        return FileManager.default.fileExists(atPath: parent) ? .needsPermission : .missing
    }

    /// Whether this process may open the file, which is how a missing Full Disk Access shows: the file exists and the open is refused.
    static func canRead(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        try? handle.close()
        return true
    }

    /// Modification time and size of the file and its write-ahead log, summed, so a pass can tell that nothing changed since the last one without copying.
    static func stamp(_ url: URL) -> Int64 {
        [url.path, url.path + "-wal"].reduce(0) { total, path in
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            return total &+ Int64((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) &+ Int64(attributes?[.size] as? Int ?? 0)
        }
    }
}
