import CloudKit
import Foundation
import GRDB
import RStore
import Synchronization

/// What the host does with cookies that arrive from, or are deleted by, another device. The blobs are the `CookieSetItem.cookies` the importing device stored; RSync never reads them.
public struct CookieHooks: Sendable {
    public var install: @Sendable (_ blobs: [Data]) async -> Void
    public var remove: @Sendable (_ blobs: [Data]) async -> Void
    public init(install: @escaping @Sendable ([Data]) async -> Void, remove: @escaping @Sendable ([Data]) async -> Void) { self.install = install; self.remove = remove }
    public static let none = CookieHooks(install: { _ in }, remove: { _ in })
}

private extension CKRecord {
    /// Page addresses, titles, folders and cookies are the person's browsing, so they ride in encrypted fields only Rick's own devices can read.
    func secret(_ key: String) -> String? { encryptedValues[key] as? String }
    func secretData(_ key: String) -> Data? { encryptedValues[key] as? Data }

    /// `local` wins when it is later, or equal and from the larger device id, so both devices decide alike.
    func isLater(than other: CKRecord, by field: String) -> Bool {
        let (mine, theirs) = (date(field) ?? .distantPast, other.date(field) ?? .distantPast)
        return mine > theirs || (mine == theirs && (string("originDevice") ?? "") > (other.string("originDevice") ?? ""))
    }

    func copyFields(from other: CKRecord, secrets: [String]) {
        for key in other.allKeys() where key != "schemaVersion" { take(key, from: other) }
        for key in secrets { encryptedValues[key] = other.encryptedValues[key] }
    }
}

/// `browser_bookmark` rows as `Bookmark` records, last writer wins on `updatedAt`.
public struct BookmarkCodec: RecordCodec {
    private static let prefix = "bm-"
    private static let secrets = ["url", "title", "folder"]

    public init() {}
    public var type: SyncType { .bookmark }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT url, title, folder, added_at, source, updated_at FROM browser_bookmark WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        record.encryptedValues["url"] = row["url"] as String
        record.encryptedValues["title"] = row["title"] as String
        record.encryptedValues["folder"] = row["folder"] as String
        record.set("addedAt", (row["added_at"] as Double?).map { Date(timeIntervalSince1970: $0) })
        record.set("source", row["source"] as String)
        record.set("updatedAt", Date(timeIntervalSince1970: row["updated_at"]))
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let url = record.secret("url"), let updated = record.date("updatedAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix)
        try db.execute(sql: """
            INSERT INTO browser_bookmark (id, url, title, folder, added_at, source, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at WHERE excluded.updated_at > browser_bookmark.updated_at
            """, arguments: [id, url, record.secret("title") ?? "", record.secret("folder") ?? "", record.date("addedAt")?.timeIntervalSince1970, record.string("source") ?? "", updated.timeIntervalSince1970])
        return .applied(touched: [id])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM browser_bookmark WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))])
    }

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        guard local.isLater(than: server, by: "updatedAt") else { return server }
        server.copyFields(from: local, secrets: Self.secrets)
        return server
    }
}

/// The newest imported history entries as `HistoryEntry` records. Visits and the last visit only grow, so the merge keeps the larger of each.
public struct HistoryCodec: RecordCodec {
    private static let prefix = "hist-"
    private static let secrets = ["url", "title"]

    public init() {}
    public var type: SyncType { .historyEntry }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT url, title, visits, last_visit, source FROM browser_history WHERE id = ? AND sync = 1", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        record.encryptedValues["url"] = row["url"] as String
        record.encryptedValues["title"] = row["title"] as String
        record.set("visits", row["visits"] as Int)
        record.set("lastVisit", Date(timeIntervalSince1970: row["last_visit"]))
        record.set("source", row["source"] as String)
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    /// Arrives with `sync` set, so removing it here queues its deletion for the other devices too.
    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let url = record.secret("url"), let last = record.date("lastVisit") else { return .ignored }
        let id = record.localID(prefix: Self.prefix)
        try db.execute(sql: """
            INSERT INTO browser_history (id, url, title, visits, last_visit, source, sync) VALUES (?, ?, ?, ?, ?, ?, 1)
            ON CONFLICT (id) DO UPDATE SET visits = max(visits, excluded.visits), last_visit = max(last_visit, excluded.last_visit),
                title = CASE WHEN excluded.title <> '' THEN excluded.title ELSE title END, sync = 1
            """, arguments: [id, url, record.secret("title") ?? "", record.int("visits") ?? 1, last.timeIntervalSince1970, record.string("source") ?? ""])
        return .applied(touched: [id])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM browser_history WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))])
    }

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        guard (local.int("visits") ?? 0) > (server.int("visits") ?? 0) || (local.date("lastVisit") ?? .distantPast) > (server.date("lastVisit") ?? .distantPast) else { return server }
        server.copyFields(from: local, secrets: Self.secrets)
        return server
    }
}

/// One domain's imported cookies as a `CookieSet` record, last writer wins on `updatedAt`. The domain and the cookies are encrypted fields.
/// A set that arrives is handed to `hooks.install` once the apply commits, and one deleted elsewhere to `hooks.remove`, because writing to a web view's cookie store is main-actor work an apply transaction cannot do.
public struct CookieSetCodec: RecordCodec {
    private static let prefix = "cks-"
    private static let secrets = ["domain", "cookies"]
    private let database: RickDatabase
    private let hooks: CookieHooks
    private let deleted = Removed()

    private final class Removed: Sendable {
        let blobs = Mutex<[Data]>([])
    }

    public init(database: RickDatabase, hooks: CookieHooks) { self.database = database; self.hooks = hooks }
    public var type: SyncType { .cookieSet }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT domain, cookies, count, source, updated_at FROM browser_cookie_set WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        record.encryptedValues["domain"] = row["domain"] as String
        record.encryptedValues["cookies"] = row["cookies"] as Data
        record.set("count", row["count"] as Int)
        record.set("source", row["source"] as String)
        record.set("updatedAt", Date(timeIntervalSince1970: row["updated_at"]))
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let domain = record.secret("domain"), let cookies = record.secretData("cookies"), let updated = record.date("updatedAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix)
        try db.execute(sql: """
            INSERT INTO browser_cookie_set (id, domain, cookies, count, updated_at, source) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET cookies = excluded.cookies, count = excluded.count, updated_at = excluded.updated_at, source = excluded.source
            WHERE excluded.updated_at > browser_cookie_set.updated_at
            """, arguments: [id, domain, cookies, record.int("count") ?? 0, updated.timeIntervalSince1970, record.string("source") ?? ""])
        return .applied(touched: [id])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        let id = String(key.name.dropFirst(Self.prefix.count))
        if let blob = try Data.fetchOne(db, sql: "SELECT cookies FROM browser_cookie_set WHERE id = ?", arguments: [id]) { deleted.blobs.withLock { $0.append(blob) } }
        try db.execute(sql: "DELETE FROM browser_cookie_set WHERE id = ?", arguments: [id])
    }

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        guard local.isLater(than: server, by: "updatedAt") else { return server }
        server.copyFields(from: local, secrets: Self.secrets)
        return server
    }
}

extension CookieSetCodec: SyncChangeSink {
    /// O(touched sets). A key that no longer has a row was a deletion, and its blob was kept by `remove`.
    public func synced(_ keys: Set<SyncKey>) async {
        let ids = keys.filter { $0.type == .cookieSet }.map { String($0.name.dropFirst(Self.prefix.count)) }
        guard !ids.isEmpty else { return }
        let gone = deleted.blobs.withLock { blobs -> [Data] in defer { blobs = [] }; return blobs }
        if !gone.isEmpty { await hooks.remove(gone) }
        let present = (try? await database.reader.read { db in
            try Data.fetchAll(db, sql: "SELECT cookies FROM browser_cookie_set WHERE id IN (\(databaseQuestionMarks(count: ids.count)))", arguments: StatementArguments(ids))
        }) ?? []
        if !present.isEmpty { await hooks.install(present) }
    }
}
