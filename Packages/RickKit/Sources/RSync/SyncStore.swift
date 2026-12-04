import CloudKit
import Foundation
import GRDB
import RStore

public extension RickDatabase {
    /// This install's sync identity. It is made with the database, never leaves it, and tells two devices' records apart.
    func syncDeviceID() async throws -> String { try await reader.read { try SyncStore.deviceID(in: $0) } }

    /// A database that has never synced takes the identity this device already had, so a reinstall is the same device to its peers and not one more row in their lists.
    /// One that has synced keeps its own, because its clocks and records already carry it.
    func adoptSyncDeviceID(_ id: String) async throws -> String {
        try await writer.write { db in
            guard try SyncStore.text(SyncStateKey.account, in: db) == nil else { return try SyncStore.deviceID(in: db) }
            try SyncStore.set(SyncStateKey.device, text: id, in: db)
            return id
        }
    }
}

/// Keys of `sync_state`.
enum SyncStateKey {
    static let engine = "engine_state"
    static let device = "device_id"
    static let account = "account"
    static let zonesReady = "schema_zone_ready"
    static let firstSyncDone = "first_sync_done"
    static let backfill = "backfill"
}

/// Reads and writes the `sync_*` tables. Every method runs in the `Database` it is given, so the caller picks the transaction.
/// Each is a primary-key lookup or upsert, O(log R) for R rows.
enum SyncStore {
    static func value(_ key: String, in db: Database) throws -> Data? {
        try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [key])
    }

    static func text(_ key: String, in db: Database) throws -> String? {
        try value(key, in: db).map { String(decoding: $0, as: UTF8.self) }
    }

    static func set(_ key: String, _ value: Data, in db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [key, value])
    }

    static func set(_ key: String, text: String, in db: Database) throws { try set(key, Data(text.utf8), in: db) }

    /// Set by `SyncApply.quiet` while a batch applies, so each record does not read it again.
    @TaskLocal static var heldDevice: String?

    static func deviceID(in db: Database) throws -> String {
        if let held = heldDevice { return held }
        guard let id = try text(SyncStateKey.device, in: db) else { throw DatabaseError(message: "sync_state has no device_id") }
        return id
    }

    /// A comma separated set kept in one `sync_state` row: the zones made, the zones whose first fetch finished, the types already queued from existing data.
    static func names(_ key: String, in db: Database) throws -> Set<String> {
        Set((try text(key, in: db) ?? "").split(separator: ",").map(String.init))
    }

    static func addNames(_ key: String, _ added: [String], in db: Database) throws {
        let have = try names(key, in: db)
        guard !have.isSuperset(of: added) else { return }
        try set(key, text: have.union(added).sorted().joined(separator: ","), in: db)
    }

    static func removeNames(_ key: String, _ removed: [String], in db: Database) throws {
        let have = try names(key, in: db)
        guard !have.isDisjoint(with: removed) else { return }
        try set(key, text: have.subtracting(removed).sorted().joined(separator: ","), in: db)
    }

    /// Everything CloudKit told this install, for a new iCloud account. Local data stays; the caller refills the outbox from it.
    static func forgetRemote(in db: Database) throws {
        for table in ["sync_record", "sync_outbox", "sync_blob", "sync_file"] { try db.execute(sql: "DELETE FROM \(table)") }
        let keys = [SyncStateKey.engine, SyncStateKey.account, SyncStateKey.zonesReady, SyncStateKey.firstSyncDone, SyncStateKey.backfill]
        try db.execute(sql: "DELETE FROM sync_state WHERE key IN (\(databaseQuestionMarks(count: keys.count)))", arguments: StatementArguments(keys))
    }

    // MARK: system fields and clocks

    static func archive(_ record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    private static func unarchive(_ data: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = true
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)
    }

    /// An empty record that carries the change tag CloudKit last gave this key, or a new one when none was sent yet. Fields are the codec's to fill.
    static func record(for key: SyncKey, in db: Database) throws -> CKRecord {
        let stored = try Data.fetchOne(db, sql: "SELECT system_fields FROM sync_record WHERE record_type = ? AND record_name = ?", arguments: [key.type.rawValue, key.name])
        return stored.flatMap(unarchive) ?? CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
    }

    /// True once CloudKit has a copy: the key has system fields. Children wait for it.
    static func isSent(_ key: SyncKey, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_record WHERE record_type = ? AND record_name = ? AND system_fields IS NOT NULL)", arguments: [key.type.rawValue, key.name]) ?? false
    }

    /// Keeps the clocks already stored for the key.
    static func saveSystemFields(of record: CKRecord, in db: Database) throws {
        guard let key = SyncKey(recordID: record.recordID) else { return }
        try db.execute(sql: """
            INSERT INTO sync_record (record_type, record_name, system_fields) VALUES (?, ?, ?)
            ON CONFLICT (record_type, record_name) DO UPDATE SET system_fields = excluded.system_fields
            """, arguments: [key.type.rawValue, key.name, archive(record)])
    }

    static func clearSystemFields(of key: SyncKey, in db: Database) throws {
        try db.execute(sql: "UPDATE sync_record SET system_fields = NULL WHERE record_type = ? AND record_name = ?", arguments: [key.type.rawValue, key.name])
    }

    static func removeRecord(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM sync_record WHERE record_type = ? AND record_name = ?", arguments: [key.type.rawValue, key.name])
    }

    /// Milliseconds per field, for the types that merge field by field.
    static func clocks(of key: SyncKey, in db: Database) throws -> [String: Int] {
        let stored = try String.fetchOne(db, sql: "SELECT clocks FROM sync_record WHERE record_type = ? AND record_name = ?", arguments: [key.type.rawValue, key.name])
        return stored.flatMap { try? JSONDecoder().decode([String: Int].self, from: Data($0.utf8)) } ?? [:]
    }

    static func setClocks(_ clocks: [String: Int], of key: SyncKey, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try db.execute(sql: """
            INSERT INTO sync_record (record_type, record_name, clocks) VALUES (?, ?, ?)
            ON CONFLICT (record_type, record_name) DO UPDATE SET clocks = excluded.clocks
            """, arguments: [key.type.rawValue, key.name, String(decoding: try encoder.encode(clocks), as: UTF8.self)])
    }

    // MARK: record size

    /// What a record costs against the 1 MB limit and a batch's byte budget: the bytes of its data and strings, a flat 16 for anything else, and an asset's file size
    /// (an asset does not count toward the limit but does ride in the request).
    static func size(of record: CKRecord) -> Int {
        record.allKeys().reduce(0) { total, key in
            if let data = record.data(key) { return total + data.count }
            if let text = record.string(key) { return total + text.utf8.count }
            if let asset = record.asset(key) { return total + (asset.fileURL.flatMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize } ?? 0) }
            return total + 16
        }
    }
}

extension CKRecord {
    func string(_ key: String) -> String? { self[key] as? String }
    func data(_ key: String) -> Data? { self[key] as? Data }
    func int(_ key: String) -> Int? { self[key] as? Int }
    func date(_ key: String) -> Date? { self[key] as? Date }
    func asset(_ key: String) -> CKAsset? { self[key] as? CKAsset }
    func reference(_ key: String) -> CKRecord.Reference? { self[key] as? CKRecord.Reference }
    /// A value of nil removes the field.
    func set<T: CKRecordValueProtocol>(_ key: String, _ value: T?) { self[key] = value }
}

/// CloudKit counts every field except an asset toward a record's 1 MB. A field that can outgrow that leaves the record as an asset (written to a scratch file)
/// and is read back into the field before a codec sees a fetched record, so codecs only ever handle the plain field.
enum SyncAssets {
    struct Rule {
        let field: String
        let asset: String
        /// The asset is used when the fields in `counted` together pass this many bytes.
        let limit: Int
        let counted: [String]
    }

    static let rules: [SyncType: Rule] = [
        .message: Rule(field: "content", asset: "contentAsset", limit: 600_000, counted: ["content", "context", "memoryJson"]),
        .segment: Rule(field: "foldJson", asset: "foldAsset", limit: 300_000, counted: ["foldJson"]),
    ]

    /// Moves the rule's field into a scratch file when the record is over its limit, or always when `force`. Returns the file so the caller can delete it after the send.
    /// O(field size) to write.
    static func spill(_ record: CKRecord, type: SyncType, force: Bool, in directory: URL) throws -> URL? {
        guard let rule = rules[type], let payload = record.data(rule.field) else { return nil }
        guard force || rule.counted.reduce(0, { $0 + (record.data($1)?.count ?? 0) }) > rule.limit else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(UUID().uuidString)
        try payload.write(to: file)
        record.set(rule.field, Data())
        record.set(rule.asset, CKAsset(fileURL: file))
        return file
    }

    /// Reads a fetched record's asset back into its field. An asset with no file (CloudKit omits it on a conflict's server copy) leaves the field as it was.
    static func fill(_ record: CKRecord, type: SyncType) throws {
        guard let rule = rules[type], let file = record.asset(rule.asset)?.fileURL else { return }
        record.set(rule.field, try Data(contentsOf: file, options: .mappedIfSafe))
    }
}
