import CryptoKit
import Foundation
import GRDB
import RHome
import RStore

/// What `sync_file` remembers about one memory file.
struct FileStamp: Equatable, Sendable {
    let mtime: Double
    let size: Int
    let sha: String
}

enum SyncFiles {
    /// Fresh values for a URL that was not asked before: a URL caches its resource values.
    static func stat(_ url: URL) -> MemoryFiles.Stat? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = values.contentModificationDate, let size = values.fileSize else { return nil }
        return MemoryFiles.Stat(mtime: date.timeIntervalSince1970, size: size)
    }

    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func remember(_ stamp: FileStamp, at path: String, in db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO sync_file (path, mtime, size, sha) VALUES (?, ?, ?, ?)", arguments: [path, stamp.mtime, stamp.size, stamp.sha])
    }

    static func forget(_ path: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM sync_file WHERE path = ?", arguments: [path])
    }

    static func stamp(_ path: String, in db: Database) throws -> FileStamp? {
        try Row.fetchOne(db, sql: "SELECT mtime, size, sha FROM sync_file WHERE path = ?", arguments: [path]).map { FileStamp(mtime: $0["mtime"], size: $0["size"], sha: $0["sha"]) }
    }

    /// Every row when `paths` is nil, else the rows of those paths, 400 at a time to stay under SQLite's variable limit. O(rows) by primary key.
    static func stamps(_ paths: [String]?, in db: Database) throws -> [String: FileStamp] {
        var found: [String: FileStamp] = [:]
        func collect(_ rows: RowCursor) throws {
            while let row = try rows.next() { found[row["path"]] = FileStamp(mtime: row["mtime"], size: row["size"], sha: row["sha"]) }
        }
        guard let paths else {
            try collect(try Row.fetchCursor(db, sql: "SELECT path, mtime, size, sha FROM sync_file"))
            return found
        }
        for start in stride(from: 0, to: paths.count, by: 400) {
            let chunk = Array(paths[start..<min(start + 400, paths.count)])
            try collect(try Row.fetchCursor(db, sql: "SELECT path, mtime, size, sha FROM sync_file WHERE path IN (\(databaseQuestionMarks(count: chunk.count)))", arguments: StatementArguments(chunk)))
        }
        return found
    }
}

/// Finds edits made to the memory folders outside the sync: by Rick's own store, by a hand edit, or while the app was closed. A file is hashed only when its modification
/// time or size is not what `sync_file` holds, so a scan costs one stat per file and one read per changed file. A change moves the record's field clocks, queues the record in
/// the outbox in the same transaction, and updates `sync_file`, so a crash cannot lose it. A file the sync itself wrote already has its row (`MemoryItemCodec.apply`) and is skipped.
struct SyncFileScan: Sendable {
    let database: RickDatabase
    let root: URL

    /// Every memory file. O(F) stats for F files, O(changed) reads, one write transaction.
    func run() async {
        var observed: [String: MemoryFiles.Stat] = [:]
        for folder in MemoryFiles.directories {
            let urls = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(folder, isDirectory: true), includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: .skipsHiddenFiles)) ?? []
            for url in urls where url.pathExtension == "md" {
                if let stat = SyncFiles.stat(url) { observed["\(folder)/\(url.lastPathComponent)"] = stat }
            }
        }
        await reconcile(observed, among: nil)
    }

    /// Only these records' files, for a change the store announced. O(names).
    func check(_ names: Set<String>) async {
        let paths = names.compactMap(MemoryFiles.slot(of:)).flatMap(\.paths)
        var observed: [String: MemoryFiles.Stat] = [:]
        for path in paths { observed[path] = SyncFiles.stat(URL(fileURLWithPath: root.appendingPathComponent(path).path)) }
        await reconcile(observed, among: paths)
    }

    /// The paths whose file differs from `sync_file` (read and hashed, only when the modification time or size moved) and the paths whose file is gone.
    private func judge(_ observed: [String: MemoryFiles.Stat], rows: [String: FileStamp], scope: [String]?) -> (fresh: [String: FileStamp], gone: [String]) {
        var fresh: [String: FileStamp] = [:], gone: [String] = []
        for path in scope.map(Set.init) ?? Set(observed.keys).union(rows.keys) {
            guard let stat = observed[path] else {
                if rows[path] != nil { gone.append(path) }
                continue
            }
            if let row = rows[path], row.mtime == stat.mtime, row.size == stat.size { continue }
            guard stat.size <= MemoryFiles.maxBytes, let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { continue }
            fresh[path] = FileStamp(mtime: stat.mtime, size: stat.size, sha: SyncFiles.sha(data))
        }
        return (fresh, gone)
    }

    /// `scope` is the paths to judge, or nil for every path with a row or a file. A path with a row and no file was deleted.
    private func reconcile(_ observed: [String: MemoryFiles.Stat], among scope: [String]?) async {
        do {
            let rows = try await database.reader.read { try SyncFiles.stamps(scope, in: $0) }
            let (fresh, gone) = judge(observed, rows: rows, scope: scope)
            let edited = fresh.filter { rows[$0.key]?.sha != $0.value.sha }.map { $0.key } + gone
            guard !fresh.isEmpty || !gone.isEmpty else { return }
            let names = Set(edited.compactMap(MemoryFiles.name(ofPath:)))
            try await database.writer.write { db in
                // A row that moved since it was read was written by a remote apply, not by the person.
                let moved = try Set((Array(fresh.keys) + gone).filter { try SyncFiles.stamp($0, in: db) != rows[$0] })
                for (path, stamp) in fresh where !moved.contains(path) { try SyncFiles.remember(stamp, at: path, in: db) }
                for path in gone where !moved.contains(path) { try SyncFiles.forget(path, in: db) }
                let stamped = Int(Date.now.timeIntervalSince1970 * 1000)
                var queued: [SyncKey] = []
                for name in names {
                    guard let slot = MemoryFiles.slot(of: name), moved.isDisjoint(with: slot.paths) else { continue }
                    let key = SyncKey(.memoryItem, name)
                    func after(_ path: String?) -> String? { path.flatMap { observed[$0] == nil ? nil : (fresh[$0]?.sha ?? rows[$0]?.sha) } }
                    let was = (live: rows[slot.live]?.sha, archived: slot.archived.flatMap { rows[$0]?.sha })
                    let latest = (live: after(slot.live), archived: after(slot.archived))
                    // A record whose files are all gone is left as it is: a forget leaves a tombstone, so a missing file is a purge or a file not here yet, never a delete.
                    guard let current = latest.live ?? latest.archived else { continue }
                    var clocks = try SyncStore.clocks(of: key, in: db)
                    let before = was.live ?? was.archived
                    if before != current { clocks["body"] = stamped }
                    if before == nil || (was.live == nil && was.archived != nil) != (latest.live == nil && latest.archived != nil) { clocks["archived"] = stamped }
                    try SyncStore.setClocks(clocks, of: key, in: db)
                    queued.append(key)
                }
                try SyncOutbox.enqueue(queued, in: db)
            }
        } catch {
            RickLog.error("Could not scan the memory folder for changes: \(RickLog.kind(error), privacy: .public)")
        }
    }
}
