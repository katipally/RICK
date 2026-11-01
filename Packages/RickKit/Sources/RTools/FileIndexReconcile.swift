import Foundation
import GRDB

struct IndexRow {
    let id: Int64, parentID: Int64, dev: Int64, ino: Int64
    let path: String, name: String
    let size: Int64, mtime: Double, isDirectory: Bool

    init(_ row: Row) {
        id = row["id"]; parentID = row["parent_id"]; dev = row["dev"]; ino = row["ino"]
        path = row["path"]; name = row["name"]; size = row["size"]; mtime = row["mtime"]; isDirectory = row["is_dir"]
    }
}

/// Rows that a listing did not show. They are removed at the end of a pass, not when first missed, so a file moved to a folder not yet read keeps its row.
struct Pending {
    var rows: [Int64: String] = [:]
}

extension FileIndex {
    enum Outcome { case unchanged, changed, created }

    // MARK: - Lookups

    func row(_ db: Database, path: String) throws -> IndexRow? {
        try Row.fetchOne(db, sql: "SELECT * FROM entry WHERE path = ?", arguments: [path]).map(IndexRow.init)
    }

    func row(_ db: Database, id: Int64) throws -> IndexRow? {
        try Row.fetchOne(db, sql: "SELECT * FROM entry WHERE id = ?", arguments: [id]).map(IndexRow.init)
    }

    func row(_ db: Database, dev: Int64, ino: Int64) throws -> IndexRow? {
        try Row.fetchOne(db, sql: "SELECT * FROM entry WHERE dev = ? AND ino = ?", arguments: [dev, ino]).map(IndexRow.init)
    }

    func folderWords(_ path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        guard let root = roots.first(where: { parent == $0 || parent.hasPrefix($0 + "/") }) else { return parent }
        return String(parent.dropFirst(root.count))
    }

    // MARK: - Reading a folder

    /// Brings the rows of one folder's direct children in line with the disk and returns its subfolders to walk. O(d) stats, then O(log N) per child that changed.
    /// A folder that cannot be read keeps its rows: a denial is not a deletion.
    func reconcile(_ folder: String, rootDevice: Int64, _ pending: inout Pending) -> [String] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder) } catch {
            let code = (error as NSError).code, posix = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            if code == NSFileReadNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES) { box.withLock { $0.status.deniedFolders += 1 } }
            return []
        }
        var children: [(name: String, path: String, stat: FileStat)] = []
        children.reserveCapacity(names.count)
        for name in names {
            let path = folder + "/" + name
            if let stat = FileStat.lstat(path), rules.includes(name: name, path: path, isDirectory: stat.isDirectory) { children.append((name, path, stat)) }
        }
        var subfolders: [String] = []
        run { db in
            guard let parent = try self.row(db, path: folder) else { return }
            let known = try Row.fetchAll(db, sql: "SELECT * FROM entry WHERE parent_id = ?", arguments: [parent.id]).map(IndexRow.init)
            let byName = Dictionary(known.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            for child in children {
                _ = try self.upsert(db, name: child.name, path: child.path, stat: child.stat, parent: parent.id, same: byName[child.name], &pending)
                if child.stat.isDirectory, child.stat.dev == rootDevice, self.rules.descends(into: child.name) { subfolders.append(child.path) }
            }
            let seen = Set(children.map(\.name))
            for row in known where !seen.contains(row.name) { pending.rows[row.id] = row.path }
        }
        return subfolders
    }

    /// One path from an event: gone means queued for removal, present means brought up to date. Returns the path when it is a folder new to the index.
    func refresh(_ db: Database, _ path: String, _ pending: inout Pending) throws -> String? {
        guard !roots.contains(path) else { return nil }
        let same = try row(db, path: path)
        guard let stat = FileStat.lstat(path) else {
            if let same { pending.rows[same.id] = same.path }
            return nil
        }
        let parentPath = (path as NSString).deletingLastPathComponent
        guard let parent = try ensureFolder(db, parentPath, &pending) else { return nil }
        let outcome = try upsert(db, name: (path as NSString).lastPathComponent, path: path, stat: stat, parent: parent, same: same, &pending)
        return stat.isDirectory && outcome == .created ? path : nil
    }

    func ensureFolder(_ db: Database, _ path: String, _ pending: inout Pending) throws -> Int64? {
        if let existing = try row(db, path: path) { return existing.id }
        guard let stat = FileStat.lstat(path), stat.isDirectory else { return nil }
        let isRoot = roots.contains(path)
        let parent = isRoot ? 0 : try ensureFolder(db, (path as NSString).deletingLastPathComponent, &pending)
        guard let parent else { return nil }
        _ = try upsert(db, name: (path as NSString).lastPathComponent, path: path, stat: stat, parent: parent, same: nil, &pending)
        return try row(db, path: path)?.id
    }

    // MARK: - Writing a row

    /// `same` is the row now at `path`. Identity is `dev:ino`: the same identity at another path is a move (or a hard link, which is left alone).
    func upsert(_ db: Database, name: String, path: String, stat: FileStat, parent: Int64, same: IndexRow?, _ pending: inout Pending) throws -> Outcome {
        if let same, same.dev == stat.dev, same.ino == stat.ino {
            guard same.size != stat.size || abs(same.mtime - stat.mtime) > 0.001 else { return .unchanged }
            try db.execute(sql: "UPDATE entry SET size = ?, mtime = ? WHERE id = ?", arguments: [stat.size, stat.mtime, same.id])
            return .changed
        }
        if let moved = try row(db, dev: stat.dev, ino: stat.ino), moved.path != path {
            let there = FileStat.lstat(moved.path)
            if there?.dev == stat.dev, there?.ino == stat.ino { return .unchanged }
            if let same { try remove(db, same) }
            try move(db, moved, to: path, name: name, parent: parent, stat: stat)
            pending.rows[moved.id] = nil
            return .changed
        }
        if let same {
            if same.isDirectory, !stat.isDirectory { try removeDescendants(db, of: same.path) }
            try db.execute(sql: "UPDATE entry SET dev = ?, ino = ?, size = ?, mtime = ?, is_dir = ?, parent_id = ? WHERE id = ?",
                           arguments: [stat.dev, stat.ino, stat.size, stat.mtime, stat.isDirectory, parent, same.id])
            return .created
        }
        guard entryCount < maxEntries else {
            box.withLock { $0.status.isCapped = true }
            return .unchanged
        }
        try db.execute(sql: "INSERT INTO entry (parent_id, dev, ino, path, name, size, mtime, is_dir) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                       arguments: [parent, stat.dev, stat.ino, path, name, stat.size, stat.mtime, stat.isDirectory])
        try index(db, id: db.lastInsertedRowID, name: name, path: path)
        entryCount += 1
        return .created
    }

    private func index(_ db: Database, id: Int64, name: String, path: String) throws {
        try db.execute(sql: "DELETE FROM entry_fts WHERE rowid = ?", arguments: [id])
        try db.execute(sql: "INSERT INTO entry_fts (rowid, name, folder) VALUES (?, ?, ?)", arguments: [id, name, folderWords(path)])
    }

    /// The row keeps its id; a folder's descendants are re-pathed with it, O(k log N).
    private func move(_ db: Database, _ row: IndexRow, to path: String, name: String, parent: Int64, stat: FileStat) throws {
        try db.execute(sql: "UPDATE entry SET parent_id = ?, path = ?, name = ?, size = ?, mtime = ? WHERE id = ?", arguments: [parent, path, name, stat.size, stat.mtime, row.id])
        try index(db, id: row.id, name: name, path: path)
        guard row.isDirectory else { return }
        let below = try Row.fetchAll(db, sql: "SELECT id, path, name FROM entry WHERE path > ? AND path < ?", arguments: [row.path + "/", row.path + "0"])
        for item in below {
            let id: Int64 = item["id"], old: String = item["path"], itemName: String = item["name"]
            let new = path + old.dropFirst(row.path.count)
            try db.execute(sql: "UPDATE entry SET path = ? WHERE id = ?", arguments: [new, id])
            try index(db, id: id, name: itemName, path: new)
        }
    }

    func removeDescendants(_ db: Database, of path: String) throws {
        try db.execute(sql: "DELETE FROM entry_fts WHERE rowid IN (SELECT id FROM entry WHERE path > ? AND path < ?)", arguments: [path + "/", path + "0"])
        try db.execute(sql: "DELETE FROM entry WHERE path > ? AND path < ?", arguments: [path + "/", path + "0"])
        entryCount -= db.changesCount
    }

    func remove(_ db: Database, _ row: IndexRow) throws {
        if row.isDirectory { try removeDescendants(db, of: row.path) }
        try db.execute(sql: "DELETE FROM entry_fts WHERE rowid = ?", arguments: [row.id])
        try db.execute(sql: "DELETE FROM entry WHERE id = ?", arguments: [row.id])
        entryCount -= db.changesCount
    }

    /// Removes what a pass saw missing and nobody claimed since. Rows are checked against the disk once more, so an event that raced the pass cannot cost a live file its row.
    func flush(_ db: Database, _ pending: inout Pending) throws {
        defer { pending.rows = [:] }
        for (id, path) in pending.rows {
            guard let row = try row(db, id: id), row.path == path, FileStat.lstat(path) == nil else { continue }
            try remove(db, row)
        }
        box.withLock { $0.status.entries = entryCount; $0.status.isCapped = entryCount >= maxEntries }
    }
}
