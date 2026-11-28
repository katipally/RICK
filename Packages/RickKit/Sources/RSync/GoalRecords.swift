import CloudKit
import Foundation
import GRDB
import RStore

/// `goals` rows as `Goal` records. A goal is small and edited by one person, so the whole record is last-writer-wins on `updatedAt`, and a tie goes to the larger device id so both devices decide alike.
/// Its check-in reminder is a `Routine` record of its own; `routineId` only names it.
public struct GoalCodec: RecordCodec {
    private static let prefix = "goal-"
    private static let columns: [(field: String, column: String)] = [
        ("title", "title"), ("why", "why"), ("targetAt", "target_at"), ("status", "status"), ("progress", "progress"), ("milestonesJson", "milestones_json"), ("cadence", "cadence"),
        ("routineId", "routine_id"), ("linksJson", "links_json"), ("proposalJson", "proposal_json"), ("checkedAt", "checked_at"), ("checkNote", "check_note"), ("createdAt", "created_at"), ("updatedAt", "updated_at"),
    ]

    public init() {}
    public var type: SyncType { .goal }

    private static func text(_ data: Data?) -> String? { data.flatMap { String(validating: $0, as: UTF8.self) } }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM goals WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        record.set("title", row["title"] as String)
        record.set("why", row["why"] as String?)
        record.set("targetAt", row["target_at"] as Date?)
        record.set("status", row["status"] as String)
        record.set("progress", row["progress"] as Double)
        record.set("milestonesJson", Data((row["milestones_json"] as String).utf8))
        record.set("cadence", row["cadence"] as String)
        record.set("routineId", row["routine_id"] as String?)
        record.set("linksJson", Data((row["links_json"] as String).utf8))
        record.set("proposalJson", (row["proposal_json"] as String?).map { Data($0.utf8) })
        record.set("checkedAt", row["checked_at"] as Date?)
        record.set("checkNote", row["check_note"] as String?)
        record.set("createdAt", row["created_at"] as Date)
        record.set("updatedAt", row["updated_at"] as Date)
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let title = record.string("title"), let status = record.string("status"), let created = record.date("createdAt"), let updated = record.date("updatedAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix)
        let values: [String: (any DatabaseValueConvertible)?] = [
            "title": title, "why": record.string("why"), "targetAt": record.date("targetAt"), "status": status, "progress": record["progress"] as? Double ?? 0,
            "milestonesJson": Self.text(record.data("milestonesJson")) ?? "[]", "cadence": record.string("cadence") ?? "none", "routineId": record.string("routineId"),
            "linksJson": Self.text(record.data("linksJson")) ?? "[]", "proposalJson": Self.text(record.data("proposalJson")), "checkedAt": record.date("checkedAt"), "checkNote": record.string("checkNote"),
            "createdAt": created, "updatedAt": updated,
        ]
        let arguments: [(any DatabaseValueConvertible)?] = [id] + Self.columns.map { values[$0.field] ?? nil } + [record.string("originDevice") ?? "", try SyncStore.deviceID(in: db)]
        // A held row is replaced only by a later edit, or an equal-time one from the larger device id.
        try db.execute(sql: """
            INSERT INTO goals (id, \(Self.columns.map(\.column).joined(separator: ", "))) VALUES (?, \(databaseQuestionMarks(count: Self.columns.count)))
            ON CONFLICT (id) DO UPDATE SET \(Self.columns.map { "\($0.column) = excluded.\($0.column)" }.joined(separator: ", "))
            WHERE excluded.updated_at > goals.updated_at OR (excluded.updated_at = goals.updated_at AND ?\(Self.columns.count + 2) > ?\(Self.columns.count + 3))
            """, arguments: StatementArguments(arguments))
        return .applied(touched: [id])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM goals WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))])
    }

    /// The later edit wins whole. If the server's is later, it is returned untouched and nothing is re-sent.
    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let (mine, theirs) = (local.date("updatedAt") ?? .distantPast, server.date("updatedAt") ?? .distantPast)
        guard mine > theirs || (mine == theirs && (local.string("originDevice") ?? "") > (server.string("originDevice") ?? "")) else { return server }
        for key in local.allKeys() where key != "schemaVersion" { server.take(key, from: local) }
        return server
    }
}

extension GoalCodec: SyncChangeSink {
    /// After the apply commits, so a list on screen reads what arrived.
    public func synced(_ keys: Set<SyncKey>) async {
        if keys.contains(where: { $0.type == .goal }) { NotificationCenter.default.post(name: .rickGoalsChanged, object: nil) }
    }
}
