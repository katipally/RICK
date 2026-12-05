import CloudKit
import Foundation
import GRDB
import RHome

/// Where each memory record's file lives, relative to the data root. A fact is `memory/<id>.md` and, once archived, `memory/archive/<id>.md`; a lesson is the same
/// under `memory/lessons/`; the profile is `memory/profile.md` and is never archived. `.journal`, `.vectors`, `.usage.json` and `.reflected` are device-local and match no path here.
enum MemoryFiles {
    /// `MemoryStore` skips a larger file, so it is neither read nor sent.
    static let maxBytes = 16_384

    struct Stat: Equatable {
        let mtime: Double
        let size: Int
    }

    struct Slot {
        let live: String
        let archived: String?
        var paths: [String] { [live] + (archived.map { [$0] } ?? []) }
    }

    static let profile = SyncName.memory(MemoryStore.profileID, kind: "profile")
    private static let folders: [(path: String, prefix: String, archived: Bool)] = [
        ("memory", "mem-", false), ("memory/archive", "mem-", true), ("memory/lessons", "lesson-", false), ("memory/lessons/archive", "lesson-", true),
    ]
    static var directories: [String] { folders.map(\.path) }

    /// A record name arrives from iCloud, so an id that could leave its folder has no slot.
    static func slot(of name: String) -> Slot? {
        if name == profile { return Slot(live: "memory/profile.md", archived: nil) }
        for (prefix, folder) in [("mem-", "memory"), ("lesson-", "memory/lessons")] where name.hasPrefix(prefix) {
            let id = String(name.dropFirst(prefix.count))
            guard !id.isEmpty, !id.hasPrefix("."), !id.contains("/"), !id.contains("\0"), !(prefix == "mem-" && id == MemoryStore.profileID) else { return nil }
            return Slot(live: "\(folder)/\(id).md", archived: "\(folder)/archive/\(id).md")
        }
        return nil
    }

    static func name(ofPath path: String) -> String? {
        let file = (path as NSString).lastPathComponent, stem = (file as NSString).deletingPathExtension, folder = (path as NSString).deletingLastPathComponent
        guard let match = folders.first(where: { $0.path == folder }) else { return nil }
        if match.path == "memory", stem == MemoryStore.profileID { return profile }
        return match.prefix + stem
    }

    /// The record's current file: the live one, else the archived copy.
    static func read(_ slot: Slot, under root: URL) -> (data: Data, archived: Bool)? {
        for (path, archived) in [(slot.live, false)] + (slot.archived.map { [($0, true)] } ?? []) {
            if let data = try? Data(contentsOf: root.appendingPathComponent(path)) { return (data, archived) }
        }
        return nil
    }

    /// The file's `written` front matter key, which says when Rick last wrote it.
    static func written(in data: Data) -> Date? {
        guard let text = String(validating: data, as: UTF8.self), text.hasPrefix("---\n") else { return nil }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst() {
            if line == "---" { return nil }
            if line.hasPrefix("written:") { return try? Date(line.dropFirst("written:".count).trimmingCharacters(in: .whitespaces), strategy: .iso8601) }
        }
        return nil
    }
}

/// `memory/*.md` files as `MemoryItem` records. The whole file is the body (front matter included, at most 16 KB), so a device that receives it holds exactly what the other wrote.
/// `body` and `archived` merge field by field on a millisecond clock; the scan and the store hooks move those clocks when a file really changed (`SyncFileScan`).
/// A forgotten fact keeps its file as a tombstone (`MemoryStore.forget`), which travels like any body. A missing file is never read as a delete: it may only not have arrived yet,
/// so its record stays as it is until the file is back. A remote deletion, which only an older version sends, still removes the file.
public struct MemoryItemCodec: RecordCodec {
    private static let fields = ["body", "archived"]
    private let root: URL
    private let memory: MemoryStore
    private let lessons: MemoryStore?

    public init(root: URL, memory: MemoryStore, lessons: MemoryStore? = nil) {
        self.root = root
        self.memory = memory
        self.lessons = lessons
    }

    public var type: SyncType { .memoryItem }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let slot = MemoryFiles.slot(of: key.name) else { return .gone }
        guard let found = MemoryFiles.read(slot, under: root) else { return .wait }
        // A file the store itself ignores stays queued instead of turning into a delete.
        guard found.data.count <= MemoryFiles.maxBytes, String(validating: found.data, as: UTF8.self) != nil else { return .wait }
        record.set("kind", key.name == MemoryFiles.profile ? "profile" : key.name.hasPrefix("lesson-") ? "lesson" : "fact")
        record.set("body", found.data)
        record.set("archived", found.archived ? 1 : 0)
        record.set("written", MemoryFiles.written(in: found.data))
        record.set("clocks", FieldClocks.encode(try SyncStore.clocks(of: key, in: db)))
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    /// Writes the winning body to the winning place. The files and their `sync_file` rows change in this transaction, so the scan never reads an applied file as a local edit,
    /// and `MemoryStore`'s hooks stay silent: the journal is this device's own history and a remote write is not in it.
    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        let name = record.recordID.recordName, key = SyncKey(.memoryItem, name)
        guard let slot = MemoryFiles.slot(of: name), let body = record.data("body"), body.count <= MemoryFiles.maxBytes, String(validating: body, as: UTF8.self) != nil else { return .ignored }
        let remoteArchived = (record.int("archived") ?? 0) != 0, remote = FieldClocks.decode(record)
        let mine = try SyncStore.clocks(of: key, in: db), device = try SyncStore.deviceID(in: db), origin = record.string("originDevice")
        if let local = MemoryFiles.read(slot, under: root) {
            let bodyWins = FieldClocks.wins("body", remote, over: mine, from: origin, against: device)
            let archivedWins = FieldClocks.wins("archived", remote, over: mine, from: origin, against: device)
            let archived = archivedWins ? remoteArchived : local.archived, data = bodyWins ? body : local.data
            if data != local.data || archived != local.archived { try place(data, archived: archived, slot: slot, in: db) }
        } else {
            try place(body, archived: remoteArchived, slot: slot, in: db)
        }
        try SyncStore.setClocks(mine.merging(remote) { max($0, $1) }, of: key, in: db)
        return .applied(touched: [name])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        guard let slot = MemoryFiles.slot(of: key.name) else { return }
        for path in slot.paths { try discard(path, in: db) }
    }

    /// Per field, the larger clock wins and a tie goes to the larger device id. A body that wins brings its kind and date with it.
    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let mine = FieldClocks.decode(local), theirs = FieldClocks.decode(server)
        var merged = theirs, won = false
        for field in Self.fields where FieldClocks.wins(field, mine, over: theirs, from: local.string("originDevice"), against: server.string("originDevice")) && local.differs(field, from: server) {
            for key in field == "body" ? ["body", "kind", "written"] : [field] { server.take(key, from: local) }
            merged[field] = mine[field] ?? 0
            won = true
        }
        if won {
            server.set("clocks", FieldClocks.encode(merged))
            server.set("originDevice", local.string("originDevice"))
        }
        return server
    }

    /// Writes through a temporary file in the same folder and a rename, so a crash leaves the old file or the new one. The other place the record could live is cleared.
    private func place(_ data: Data, archived: Bool, slot: MemoryFiles.Slot, in db: Database) throws {
        guard let target = archived ? slot.archived : slot.live else { return }
        let url = root.appendingPathComponent(target), manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let kept = try? manager.attributesOfItem(atPath: url.path)
        try data.write(to: url, options: .atomic)
        var restored: [FileAttributeKey: Any] = [:]
        restored[.posixPermissions] = kept?[.posixPermissions]
        #if canImport(UIKit)
        restored[.protectionKey] = kept?[.protectionKey]
        #endif
        try? manager.setAttributes(restored.compactMapValues { $0 }, ofItemAtPath: url.path)
        guard let stat = SyncFiles.stat(URL(fileURLWithPath: url.path)) else { return }
        try SyncFiles.remember(FileStamp(mtime: stat.mtime, size: stat.size, sha: SyncFiles.sha(data)), at: target, in: db)
        for other in slot.paths where other != target { try discard(other, in: db) }
    }

    private func discard(_ path: String, in db: Database) throws {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(path))
        try SyncFiles.forget(path, in: db)
    }
}

extension MemoryItemCodec: SyncChangeSink {
    /// The store's cached index checks only two modification dates, and a remote write can land inside its own save, so each store is told to read its folder again, and to say which records changed.
    public func synced(_ keys: Set<SyncKey>) async {
        func ids(lessons: Bool) -> [String] {
            keys.filter { $0.type == .memoryItem && $0.name.hasPrefix("lesson-") == lessons }
                .compactMap { MemoryFiles.slot(of: $0.name) }.map { URL(fileURLWithPath: $0.live).deletingPathExtension().lastPathComponent }
        }
        let facts = ids(lessons: false), taught = ids(lessons: true)
        if !facts.isEmpty { await memory.synced(facts) }
        if !taught.isEmpty { await lessons?.synced(taught) }
    }
}
