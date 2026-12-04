import CloudKit
import Foundation
import GRDB
import RHome
import RStore

/// A record on its way over the direct link: its fields as plain values, so the other side rebuilds a `CKRecord` and runs the same codec `apply` that a fetched one does.
struct LinkedRecord: Codable, Sendable {
    enum Field: Codable, Sendable {
        case text(String), whole(Int), real(Double), time(Date), bytes(Data), parent(name: String, action: Int)
    }

    let type: String
    let name: String
    let fields: [String: Field]

    /// Nil when a field has a kind the link does not carry (an asset, a list); iCloud takes that record.
    init?(_ record: CKRecord) {
        var fields: [String: Field] = [:]
        for key in record.allKeys() {
            switch record[key] {
            case let value as String: fields[key] = .text(value)
            case let value as Data: fields[key] = .bytes(value)
            case let value as Date: fields[key] = .time(value)
            case let value as CKRecord.Reference: fields[key] = .parent(name: value.recordID.recordName, action: Int(value.action.rawValue))
            case let value as Int: fields[key] = .whole(value)
            case let value as Double: fields[key] = .real(value)
            default: return nil
            }
        }
        (type, name, self.fields) = (record.recordType, record.recordID.recordName, fields)
    }

    /// The record name prefix each reference field must point at, so a peer cannot aim a record at a parent of the wrong kind.
    private static let parentPrefixes: [SyncType: [String: String]] = [.message: ["segment": "seg-"]]

    /// Nil unless the name belongs to the type, every field key is one CloudKit accepts (it raises an exception that cannot be caught otherwise) and every reference points at the
    /// kind of parent its field expects, so the peer cannot make a record the type's codec would not recognise.
    var record: CKRecord? {
        guard let kind = SyncType(rawValue: type), SyncName.type(named: name) == kind else { return nil }
        let record = CKRecord(recordType: type, recordID: SyncKey(kind, name).recordID)
        for (key, field) in fields {
            guard key.wholeMatch(of: /[A-Za-z0-9_]{1,255}/) != nil else { return nil }
            switch field {
            case .text(let value): record.set(key, value)
            case .whole(let value): record.set(key, value)
            case .real(let value): record.set(key, value)
            case .time(let value): record.set(key, value)
            case .bytes(let value): record.set(key, value)
            case .parent(let parent, let action):
                guard let prefix = Self.parentPrefixes[kind]?[key], parent.hasPrefix(prefix), let zone = SyncName.type(named: parent)?.zone.id,
                      let raw = UInt(exactly: action), let action = CKRecord.ReferenceAction(rawValue: raw) else { return nil }
                record.set(key, CKRecord.Reference(recordID: CKRecord.ID(recordName: parent, zoneID: zone), action: action))
            }
        }
        return record
    }
}

extension SyncCoordinator {
    /// Conversations and their messages are what the person watches for, so they are what the link carries first. Everything else still goes through iCloud alone.
    static let linkedTypes: Set<SyncType> = [.segment, .message]
    /// A record bigger than this stays with iCloud, which spills it into an asset; a batch stays well under the link's frame limit.
    private static let linkRecordLimit = 400_000, linkBatchLimit = 800_000, linkRows = 100, linkTail = 20

    /// Turns the direct link on with `send`, which hands one batch to the peer and says whether it took it, or off with nil. From here on each outbox row of a linked type is also sent
    /// to the peer as soon as it is queued. The newest few chat rows still queued when the link opens go too, so what was written just before it opened is not left to iCloud alone;
    /// older rows are iCloud's.
    public func setLink(send: (@Sendable (Data) async -> Bool)?) async {
        guard send != nil else { linkOut = nil; return }
        // The `(record_type, seq)` index, O(log Q + linkTail). The link opens only once its start is known, so a row queued meanwhile cannot send the whole outbox.
        linkedSeq = (try? await database.reader.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT COALESCE((SELECT MIN(seq) - 1 FROM (SELECT seq FROM sync_outbox WHERE record_type IN (?, ?) ORDER BY seq DESC LIMIT ?)),
                                (SELECT COALESCE(MAX(seq), 0) FROM sync_outbox))
                """, arguments: [SyncType.segment.rawValue, SyncType.message.rawValue, Self.linkTail])
        }) ?? 0
        linkOut = send
        await sendLinked()
    }

    /// Applies records the peer sent over the link, through the codecs a fetched record goes through. The peer's copy in iCloud arrives later and applies again to the same result,
    /// so a record seen twice changes nothing the second time. O(records).
    public func receiveLinked(_ payload: Data) async {
        guard let wire = try? JSONDecoder().decode([LinkedRecord].self, from: payload) else { return }
        let records = wire.compactMap { item in SyncType(rawValue: item.type).flatMap { Self.linkedTypes.contains($0) ? item.record : nil } }
        guard !records.isEmpty else { return }
        await apply(modifications: records, deletions: [], linked: true)
    }

    /// Encodes the outbox rows queued since the last call and sends them. One run at a time; a call during a run asks it to go round again. O(rows queued).
    func sendLinked() async {
        guard !linkSending else { linkAgain = true; return }
        linkSending = true
        defer { linkSending = false }
        var more = true
        while more || linkAgain {
            linkAgain = false
            guard let send = linkOut else { return }
            let from = linkedSeq, known = codecs
            let batch: (last: Int64, count: Int, groups: [[LinkedRecord]])
            do {
                batch = try await database.reader.read { db in
                    let entries = try SyncOutbox.next(after: from, limit: Self.linkRows, in: db)
                    var groups: [[LinkedRecord]] = [[]], bytes = 0
                    for entry in entries where !entry.isDelete && Self.linkedTypes.contains(entry.key.type) {
                        guard let codec = known[entry.key.type] else { continue }
                        let record = try SyncStore.record(for: entry.key, in: db)
                        guard case .send = try codec.encode(entry.key, into: record, in: db, link: true) else { continue }
                        let size = SyncStore.size(of: record)
                        guard size <= Self.linkRecordLimit, let wire = LinkedRecord(record) else { continue }
                        if bytes + size > Self.linkBatchLimit, !groups[groups.count - 1].isEmpty { (groups, bytes) = (groups + [[]], 0) }
                        groups[groups.count - 1].append(wire)
                        bytes += size
                    }
                    return (entries.last?.seq ?? from, entries.count, groups)
                }
            } catch {
                RickLog.error("Could not read records to send over the link: \(RickLog.kind(error), privacy: .public)")
                return
            }
            if linkedSeq == from { linkedSeq = batch.last }
            more = batch.count == Self.linkRows
            for group in batch.groups where !group.isEmpty {
                guard let body = try? JSONEncoder().encode(group), await send(body) else { break }
            }
        }
    }
}
