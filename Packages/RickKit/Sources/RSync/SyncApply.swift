import CloudKit
import Foundation
import GRDB
import RHome
import RStore

enum SyncApply {
    /// Runs `body` with the change triggers silenced. The flag is set and cleared in the caller's transaction, so a rollback or a crash leaves it 0.
    /// The device id is read once for the whole body, so a codec's per-record lookup is free.
    static func quiet<T>(_ db: Database, _ body: () throws -> T) throws -> T {
        try db.execute(sql: "UPDATE sync_flag SET applying = 1")
        let result = try SyncStore.$heldDevice.withValue(try? SyncStore.deviceID(in: db), operation: body)
        try db.execute(sql: "UPDATE sync_flag SET applying = 0")
        return result
    }

    /// The conversation a message row belongs to, read before the row is removed, since afterwards nothing says where it was. One primary key read, O(log N).
    static func segment(ofMessage key: SyncKey, in db: Database) throws -> String? {
        guard key.type == .message else { return nil }
        return try String.fetchOne(db, sql: "SELECT segment_id FROM message WHERE id = ?", arguments: [String(key.name.dropFirst("msg-".count))])
    }

    /// The conversations as the sinks read them: a segment key for each.
    static func segmentKeys(_ segments: Set<String>) -> Set<SyncKey> { Set(segments.map { SyncKey(.segment, SyncName.segment($0)) }) }
}

private struct Chunk: Sendable {
    var keys = Set<SyncKey>()
    var segments = Set<String>()
}

private enum Item: Sendable {
    case remove(SyncKey)
    case save(CKRecord)

    /// Deletions, then conversations, then messages, then the rest (routines among them), then routine runs, so a child finds its parent.
    var rank: Int {
        switch self {
        case .remove: 0
        case .save(let record):
            switch record.recordType {
            case SyncType.segment.rawValue: 1
            case SyncType.message.rawValue: 2
            case SyncType.routineRun.rawValue: 4
            default: 3
            }
        }
    }

    var cost: Int {
        switch self {
        case .remove: 64
        case .save(let record): SyncStore.size(of: record)
        }
    }
}

extension SyncCoordinator {
    /// Applies one page of fetched changes in write transactions of at most `applyRecords` records or `applyBytes` bytes. A page is already in memory when it arrives, so
    /// the chunking bounds the transaction, not the page. O(N) records in O(N / applyRecords) transactions, each with one derived refresh per touched conversation.
    func apply(modifications: [CKRecord], deletions: [CKRecord.ID], linked: Bool = false) async {
        let removals: [Item] = deletions.compactMap { id in SyncKey(recordID: id).map { .remove($0) } }
        let saves: [Item] = modifications.compactMap { record in SyncKey(recordID: record.recordID) == nil ? nil : .save(record) }
        let unordered = removals + saves
        let items = (0...4).flatMap { rank in unordered.filter { $0.rank == rank } }
        for record in modifications where !linked {
            guard let zone = SyncKey(recordID: record.recordID)?.type.zone, case .collecting(var seen)? = reconciling[zone] else { continue }
            seen.insert(record.recordID.recordName)
            reconciling[zone] = .collecting(seen)
        }
        var chunk: [Item] = [], bytes = 0
        for item in items {
            chunk.append(item)
            bytes += item.cost
            guard chunk.count >= options.applyRecords || bytes >= options.applyBytes else { continue }
            await applyChunk(chunk, linked: linked)
            (chunk, bytes) = ([], 0)
        }
        if !chunk.isEmpty { await applyChunk(chunk, linked: linked) }
    }

    /// A `linked` record came from the peer and not from iCloud, so it has no server change tag to keep; iCloud's own copy brings it.
    private func applyChunk(_ items: [Item], linked: Bool) async {
        let known = codecs
        // Large payloads are read from their files before the write transaction opens, so the writer lock covers only SQL.
        let items = items.filter { item in
            guard case .save(let record) = item, let key = SyncKey(recordID: record.recordID) else { return true }
            do { try SyncAssets.fill(record, type: key.type); return true } catch {
                RickLog.error("A record from iCloud could not be applied: \(RickLog.kind(error), privacy: .public)")
                return false
            }
        }
        do {
            let done = try await database.writer.write { db -> Chunk in
                var done = Chunk()
                try SyncApply.quiet(db) {
                    for item in items {
                        do {
                            try db.inSavepoint {
                                switch item {
                                case .remove(let key):
                                    if let segment = try SyncApply.segment(ofMessage: key, in: db) { done.segments.insert(segment) }
                                    try known[key.type]?.remove(key, in: db)
                                    try SyncStore.removeRecord(key, in: db)
                                    // The record is gone for everyone, so a local edit still queued for it has nothing to go to.
                                    try db.execute(sql: "DELETE FROM sync_outbox WHERE record_type = ? AND record_name = ?", arguments: [key.type.rawValue, key.name])
                                    done.keys.insert(key)
                                case .save(let record):
                                    guard let key = SyncKey(recordID: record.recordID), let codec = known[key.type] else { break }
                                    guard case .applied(let touched) = try codec.apply(record, in: db) else { break }
                                    if !linked { try SyncStore.saveSystemFields(of: record, in: db) }
                                    done.keys.insert(key)
                                    if key.type == .segment || key.type == .message { done.segments.formUnion(touched) }
                                }
                                return .commit
                            }
                        } catch {
                            RickLog.error("A record from iCloud could not be applied: \(RickLog.kind(error), privacy: .public)")
                        }
                    }
                    try SessionManager.refreshDerived(done.segments, in: db)
                }
                return done
            }
            // A message held back for a conversation that reached this device over the link can go once iCloud's copy of the conversation stores its system fields.
            if !linked, !waitingOnParent.isEmpty, let engine, done.keys.contains(where: { $0.type == .segment }) {
                let released = Array(waitingOnParent)
                engine.state.add(pendingRecordZoneChanges: released.map { .saveRecord($0) })
                waitingOnParent = []
                sendNow(released, via: engine)
            }
            await notify(done.keys.union(SyncApply.segmentKeys(done.segments)))
        } catch {
            RickLog.error("Could not apply changes from iCloud: \(RickLog.kind(error), privacy: .public)")
            publish(SyncStatus(failure: error))
        }
    }

    func notify(_ keys: Set<SyncKey>) async {
        guard !keys.isEmpty else { return }
        for sink in sinks { await sink.synced(keys) }
    }

    /// After the change token expired and the zone was fetched again from the start: a local row CloudKit once had (it has system fields) that the refetch did not return
    /// was deleted elsewhere in the meantime. A row still queued to send, or never sent, is kept. O(synced rows of the zone), once. An empty refetch is not trusted: it is
    /// more likely an incremental fetch than a zone with nothing in it.
    func reconcileDeletes(_ zone: SyncZone, seen: Set<String>) async {
        guard !seen.isEmpty else { return }
        let types = SyncType.allCases.filter { $0.zone == zone }.map(\.rawValue), known = codecs
        do {
            let (removed, segments) = try await database.writer.write { db -> (Set<SyncKey>, Set<String>) in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT record_type, record_name FROM sync_record
                    WHERE system_fields IS NOT NULL AND record_type IN (\(databaseQuestionMarks(count: types.count)))
                      AND NOT EXISTS (SELECT 1 FROM sync_outbox o WHERE o.record_type = sync_record.record_type AND o.record_name = sync_record.record_name)
                    """, arguments: StatementArguments(types))
                let stale = rows.compactMap { row -> SyncKey? in
                    guard let type = SyncType(rawValue: row["record_type"]), !seen.contains(row["record_name"] as String) else { return nil }
                    return SyncKey(type, row["record_name"])
                }
                var segments = Set<String>()
                try SyncApply.quiet(db) {
                    for key in stale {
                        if let segment = try SyncApply.segment(ofMessage: key, in: db) { segments.insert(segment) }
                        try known[key.type]?.remove(key, in: db)
                        try SyncStore.removeRecord(key, in: db)
                    }
                }
                return (Set(stale), segments)
            }
            if !removed.isEmpty { RickLog.notice("Removed \(removed.count) local records that were deleted in iCloud while this device was away") }
            await notify(removed.union(SyncApply.segmentKeys(segments)))
        } catch {
            RickLog.error("Could not reconcile deletions from iCloud: \(RickLog.kind(error), privacy: .public)")
        }
    }
}
