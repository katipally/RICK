import Foundation
import GRDB
import RHome
import RStore

/// The durable queue of records waiting to go to iCloud. One row per record (`UNIQUE (record_type, record_name)`), so a second edit replaces the first and the
/// queue never holds more rows than there are records. Triggers fill it for chat and routine writes; `SyncCoordinator.enqueue` fills it for everything else.
enum SyncOutbox {
    struct Entry: Sendable {
        let key: SyncKey
        let isDelete: Bool
        let seq: Int64
    }

    /// Queues a save. A key whose row or file is gone by the time it is sent becomes a delete there. O(K log Q) for K keys.
    static func enqueue(_ keys: [SyncKey], in db: Database) throws {
        for key in keys {
            try db.execute(sql: "INSERT OR REPLACE INTO sync_outbox (record_type, record_name, op, queued_at) VALUES (?, ?, 'save', CURRENT_TIMESTAMP)", arguments: [key.type.rawValue, key.name])
        }
    }

    /// The next `limit` entries queued after `seq`, oldest first. A rowid range scan, O(log Q + limit).
    static func next(after seq: Int64, limit: Int, in db: Database) throws -> [Entry] {
        try Row.fetchAll(db, sql: "SELECT seq, record_type, record_name, op FROM sync_outbox WHERE seq > ? ORDER BY seq LIMIT ?", arguments: [seq, limit]).compactMap { decode($0) }
    }

    /// The next `limit` chat entries queued after `seq`, oldest first. The `(record_type, seq)` index, O(log Q + limit).
    static func chat(after seq: Int64, limit: Int, in db: Database) throws -> [Entry] {
        try Row.fetchAll(db, sql: "SELECT seq, record_type, record_name, op FROM sync_outbox WHERE seq > ? AND record_type IN (?, ?) ORDER BY seq LIMIT ?",
                         arguments: [seq, SyncType.segment.rawValue, SyncType.message.rawValue, limit]).compactMap { decode($0) }
    }

    /// The `UNIQUE (record_type, record_name)` index, O(log Q).
    static func entry(for key: SyncKey, in db: Database) throws -> Entry? {
        try Row.fetchOne(db, sql: "SELECT seq, record_type, record_name, op FROM sync_outbox WHERE record_type = ? AND record_name = ?", arguments: [key.type.rawValue, key.name]).flatMap { decode($0) }
    }

    private static func decode(_ row: Row) -> Entry? {
        guard let type = SyncType(rawValue: row["record_type"]) else { return nil }
        return Entry(key: SyncKey(type, row["record_name"]), isDelete: (row["op"] as String) == "delete", seq: row["seq"])
    }

    /// Removes the row only if it is still the one that was sent: an edit made while the send was in flight has a newer `seq` and stays queued.
    static func remove(_ key: SyncKey, seq: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM sync_outbox WHERE record_type = ? AND record_name = ? AND seq = ?", arguments: [key.type.rawValue, key.name, seq])
    }

    /// Queues what already exists locally for these types, so history made before sync was on (or lost with a zone) reaches iCloud. Keys already queued keep their place.
    /// Memory and settings are files and are queued by their own scan. One pass per type, O(rows), at most once per account.
    static func backfill(_ types: Set<SyncType>, in db: Database) throws {
        let sources: [(SyncType, String)] = [
            (.segment, "SELECT 'Segment', 'seg-' || id FROM segment"),
            (.message, "SELECT 'Message', 'msg-' || id FROM message WHERE status <> 'streaming'"),
            (.routine, "SELECT 'Routine', 'rt-' || id FROM routines"),
            (.routineRun, "SELECT 'RoutineRun', 'run-' || routine_id || '-' || strftime('%s', slot_at) FROM routine_runs"),
            (.goal, "SELECT 'Goal', 'goal-' || id FROM goals"),
            (.bookmark, "SELECT 'Bookmark', 'bm-' || id FROM browser_bookmark"),
            (.historyEntry, "SELECT 'HistoryEntry', 'hist-' || id FROM browser_history WHERE sync = 1"),
            (.cookieSet, "SELECT 'CookieSet', 'cks-' || id FROM browser_cookie_set"),
        ]
        for (type, select) in sources where types.contains(type) {
            try db.execute(sql: "INSERT OR IGNORE INTO sync_outbox (record_type, record_name, op, queued_at) SELECT *, 'save', CURRENT_TIMESTAMP FROM (\(select))")
        }
        if types.contains(.message) { try db.execute(sql: "INSERT OR IGNORE INTO sync_blob (file, state) SELECT DISTINCT file, 'pending' FROM attachment_ref") }
        if !types.isDisjoint(with: [.memoryItem, .settings]) { try db.execute(sql: "DELETE FROM sync_file") }
    }

    /// One yield per commit that touched `sync_outbox`, newest wins. Trigger-made writes count, because SQLite's update hook reports them.
    /// O(1) per commit; the stream ends the observation when its consumer stops.
    static func changes(in database: RickDatabase) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = DatabaseRegionObservation(tracking: Table("sync_outbox").all())
            let cancellable = observation.start(in: database.writer, onError: { RickLog.error("The iCloud outbox observation stopped: \(RickLog.kind($0), privacy: .public)") }, onChange: { _ in continuation.yield() })
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }
}
