import CloudKit
import Foundation
import GRDB
import RStore

/// `agenda` rows as `Agenda` records. What an item is, when it runs and its status go together to the copy with the later `updatedAt` (a tie to the incoming one).
/// What a run produced is the Mac's, since watches run there: the Mac never takes it from iCloud once the item exists, and the phone always does. `check_state` stays on the Mac.
public struct AgendaCodec: RecordCodec {
    private enum Value { case text, date, int, double }
    private static let prefix = "agenda-"
    private static let item: [(column: String, field: String, value: Value)] = [
        ("kind", "kind", .text), ("title", "title", .text), ("note", "note", .text), ("cadence_json", "cadenceJson", .text), ("zone", "zone", .text),
        ("active_start", "activeStart", .int), ("active_end", "activeEnd", .int), ("check_json", "checkJson", .text), ("status", "status", .text),
        ("next_at", "nextAt", .date), ("completed_at", "completedAt", .date), ("chat_id", "chatId", .text), ("task_id", "taskId", .text),
        ("created_at", "createdAt", .date), ("updated_at", "updatedAt", .date),
    ]
    private static let result: [(column: String, field: String, value: Value)] = [
        ("outcome", "outcome", .text), ("outcome_note", "outcomeNote", .text), ("outcome_at", "outcomeAt", .date), ("matter", "matter", .text),
        ("cost_usd", "costUsd", .double), ("notified_at", "notifiedAt", .date),
    ]
    private let onScheduleChanged: @Sendable () async -> Void

    /// The Mac passes a closure that posts `announceScheduleChange` so the scheduler plans again; the phone passes one that refreshes its reminder alerts.
    public init(onScheduleChanged: @escaping @Sendable () async -> Void) { self.onScheduleChanged = onScheduleChanged }

    public var type: SyncType { .agenda }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM agenda WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        for (column, field, value) in Self.item + Self.result {
            switch value {
            case .text: record.set(field, row[column] as String?)
            case .date: record.set(field, row[column] as Date?)
            case .int: record.set(field, row[column] as Int?)
            case .double: record.set(field, row[column] as Double?)
            }
        }
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    private static func values(_ fields: [(column: String, field: String, value: Value)], of record: CKRecord) -> [(String, (any DatabaseValueConvertible)?)] {
        fields.map { column, field, value in
            let found: (any DatabaseValueConvertible)? = switch value {
            case .text: record.string(field)
            case .date: record.date(field)
            case .int: record.int(field)
            case .double: (record[field] as? Double) ?? 0
            }
            return (column, found)
        }
    }

    /// A kind or status this version does not know is left out rather than failing the table's checks.
    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let kind = record.string("kind"), AgendaKind(rawValue: kind) != nil, let status = record.string("status"), AgendaStatus(rawValue: status) != nil,
              record.string("title") != nil, record.string("cadenceJson") != nil, record.date("createdAt") != nil, let updated = record.date("updatedAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix)
        guard let held = try Row.fetchOne(db, sql: "SELECT updated_at, completed_at FROM agenda WHERE id = ?", arguments: [id]) else {
            let columns = Self.values(Self.item + Self.result, of: record)
            let arguments: [(any DatabaseValueConvertible)?] = [id] + columns.map(\.1)
            try db.execute(sql: "INSERT INTO agenda (id, \(columns.map(\.0).joined(separator: ", "))) VALUES (?, \(databaseQuestionMarks(count: columns.count)))",
                           arguments: StatementArguments(arguments))
            return .applied(touched: [id])
        }
        var changes = (held["updated_at"] as Date) <= updated ? Self.values(Self.item, of: record) : []
        #if os(macOS)
        // A reminder the Mac surfaced and the person then finished or snoozed on the phone ends here too. The Mac's own surfacing never moves `updated_at`, so only their change gets this far.
        if !changes.isEmpty, record.date("notifiedAt") == nil, record.string("status") == AgendaStatus.snoozed.rawValue || record.date("completedAt") != held["completed_at"] as Date? {
            changes.append(("notified_at", nil))
        }
        #else
        changes += Self.values(Self.result, of: record)
        #endif
        if !changes.isEmpty {
            let arguments: [(any DatabaseValueConvertible)?] = changes.map(\.1) + [id]
            try db.execute(sql: "UPDATE agenda SET \(changes.map { "\($0.0) = ?" }.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(arguments))
        }
        return .applied(touched: [id])
    }

    /// Its runs go with it (`ON DELETE CASCADE`).
    public func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM agenda WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))])
    }

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        if (local.date("updatedAt") ?? .distantPast) > (server.date("updatedAt") ?? .distantPast) {
            for field in Self.item.map(\.field) + ["originDevice"] { server.take(field, from: local) }
        }
        #if os(macOS)
        for field in Self.result.map(\.field) { server.take(field, from: local) }
        #endif
        return server
    }
}

extension AgendaCodec: SyncChangeSink {
    public func synced(_ keys: Set<SyncKey>) async {
        guard keys.contains(where: { $0.type == .agenda }) else { return }
        await onScheduleChanged()
    }
}
