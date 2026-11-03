import CryptoKit
import Foundation
import GRDB
import RChat
import RHome

/// The audit log. Rows are only ever appended: triggers refuse updates and deletes, and each row's hash covers the previous row's hash,
/// so an edit, a removed row or a reordering anywhere in the middle breaks `verify`. Removing the newest rows leaves a valid shorter chain,
/// so the head hash returned by `head()` can be kept elsewhere to catch that.
public actor AuditStore: AuditLogging {
    static let genesis = String(repeating: "0", count: 64)
    private let writer: any DatabaseWriter

    public init(database: RickDatabase) { writer = database.writer }

    static func install(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE audit (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                ts INTEGER NOT NULL,
                phase TEXT NOT NULL,
                task_id TEXT,
                caller TEXT NOT NULL,
                tool TEXT NOT NULL,
                action TEXT NOT NULL,
                risk TEXT NOT NULL,
                summary TEXT NOT NULL,
                args_digest TEXT NOT NULL,
                decision TEXT NOT NULL,
                decided_by TEXT NOT NULL,
                result TEXT,
                outward INTEGER NOT NULL,
                ref INTEGER,
                undo TEXT,
                prev_hash TEXT NOT NULL,
                hash TEXT NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX audit_ts ON audit (ts)")
        try db.execute(sql: "CREATE TRIGGER audit_no_update BEFORE UPDATE ON audit BEGIN SELECT RAISE(ABORT, 'audit is append-only'); END")
        try db.execute(sql: "CREATE TRIGGER audit_no_delete BEFORE DELETE ON audit BEGIN SELECT RAISE(ABORT, 'audit is append-only'); END")
    }

    /// O(log n): reads the newest hash through the primary key, then inserts. The write transaction serializes concurrent appends.
    @discardableResult
    public func append(_ entry: AuditEntry) async throws -> Int64 {
        try await writer.shieldedWrite { db in
            let previous = try String.fetchOne(db, sql: "SELECT hash FROM audit ORDER BY seq DESC LIMIT 1") ?? Self.genesis
            let fields = Self.fields(entry)
            try db.execute(sql: """
                INSERT INTO audit (ts, phase, task_id, caller, tool, action, risk, summary, args_digest, decision, decided_by, result, outward, ref, undo, prev_hash, hash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: StatementArguments(Self.values(entry).map { $0?.databaseValue ?? .null } + [previous.databaseValue, Self.hash(previous, fields).databaseValue]))
            return db.lastInsertedRowID
        }
    }

    /// Newest first. O(log n + limit) on `audit_ts` or the primary key. Rows that no longer decode are skipped, never fatal.
    public func recent(limit: Int = 50, since: Date? = nil) async throws -> [AuditRecord] {
        try await writer.shieldedRead { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM audit WHERE ts >= ? ORDER BY seq DESC LIMIT ?", arguments: [since.map(Self.millis) ?? 0, max(limit, 0)])
            return rows.compactMap { row in
                guard let entry = Self.entry(row) else { RickLog.error("Skipped unreadable audit row \(row["seq"] as Int64? ?? 0)"); return nil }
                return AuditRecord(seq: row["seq"], entry: entry)
            }
        }
    }

    /// The hash of the newest row; keep it elsewhere to prove later that nothing after it was cut off. Nil for an empty log.
    public func head() async throws -> String? {
        try await writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT hash FROM audit ORDER BY seq DESC LIMIT 1") }
    }

    /// Recomputes every hash after row `after` (0 for the whole log). O(n) time, O(1) memory: rows stream from a cursor.
    /// A row that cannot be read, a changed field, a changed link or a gap in `seq` is reported at that row.
    public func verify(after: Int64 = 0) async throws -> AuditVerification {
        try await writer.shieldedRead { db in
            guard var expected = after > 0 ? try String.fetchOne(db, sql: "SELECT hash FROM audit WHERE seq = ?", arguments: [after]) : Self.genesis else { return AuditVerification(rows: 0, brokenAt: after, reason: "Row \(after) is missing.") }
            var count = 0, lastSeq = after
            let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM audit WHERE seq > ? ORDER BY seq", arguments: [after])
            while let row = try cursor.next() {
                let seq: Int64 = row["seq"]
                func broken(_ why: String) -> AuditVerification { AuditVerification(rows: count, brokenAt: seq, reason: why) }
                guard let entry = Self.entry(row) else { return broken("Row cannot be read.") }
                if seq != lastSeq + 1 { return broken("Rows are missing before this one.") }
                guard (row["prev_hash"] as String?) == expected else { return broken("Link to the previous row does not match.") }
                guard (row["hash"] as String?) == Self.hash(expected, Self.fields(entry)) else { return broken("Row content does not match its hash.") }
                expected = row["hash"]; lastSeq = seq; count += 1
            }
            return AuditVerification(rows: count, brokenAt: nil, reason: nil)
        }
    }

    private static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    private static func values(_ e: AuditEntry) -> [DatabaseValueConvertible?] {
        [millis(e.at), e.phase.rawValue, e.taskID, e.caller, e.tool, e.action, e.risk.rawValue, e.summary, e.argsDigest, e.decision.rawValue, e.decidedBy, e.result, e.outward ? 1 : 0, e.ref, e.undo]
    }

    private static func entry(_ row: Row) -> AuditEntry? {
        guard let phase = (row["phase"] as String?).flatMap(AuditEntry.Phase.init), let risk = (row["risk"] as String?).flatMap(Risk.init),
              let decision = (row["decision"] as String?).flatMap(AuditEntry.Decision.init), let ts = row["ts"] as Int64?,
              let caller = row["caller"] as String?, let tool = row["tool"] as String?, let action = row["action"] as String?,
              let summary = row["summary"] as String?, let digest = row["args_digest"] as String?, let by = row["decided_by"] as String?,
              let outward = row["outward"] as Int64? else { return nil }
        return AuditEntry(at: Date(timeIntervalSince1970: Double(ts) / 1000), phase: phase, taskID: row["task_id"], caller: caller, tool: tool, action: action, risk: risk,
                          summary: summary, argsDigest: digest, decision: decision, decidedBy: by, result: row["result"], outward: outward != 0, ref: row["ref"], undo: row["undo"])
    }

    /// Length-prefixed, so no value can imitate a field boundary.
    private static func fields(_ e: AuditEntry) -> String {
        values(e).map { value -> String in
            let text = (value?.databaseValue.storage.value).map { "\($0)" } ?? "\u{0}"
            return "\(text.utf8.count):\(text)"
        }.joined()
    }

    private static func hash(_ previous: String, _ fields: String) -> String {
        SHA256.hash(data: Data((previous + fields).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
