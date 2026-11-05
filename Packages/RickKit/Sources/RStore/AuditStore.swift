import CryptoKit
import Foundation
import GRDB
import RChat
import RHome

/// How long audit rows stay. Retention only ever cuts the oldest rows, and always keeps the newest one so the chain has a tip to extend.
public struct AuditRetention: Sendable, Equatable {
    public var maxAge: TimeInterval = 90 * 24 * 3600
    public var keepRows = 100_000
    public init() {}
}

/// The audit log. Rows are only ever appended: triggers refuse updates and deletes, and each row's hash covers the previous row's hash,
/// so an edit, a removed row or a reordering anywhere in the middle breaks `verify`. Removing the newest rows leaves a valid shorter chain,
/// so the head hash returned by `head()` can be kept elsewhere to catch that. Retention is the one way rows leave: it records the last
/// removed row's hash in `audit_checkpoint` first, the delete trigger allows only rows at or below that checkpoint, the checkpoint triggers accept only a hash that matches an existing row below the newest, and `verify` starts from it.
public actor AuditStore: AuditLogging {
    static let genesis = String(repeating: "0", count: 64)
    private let writer: any DatabaseWriter
    private var retention: AuditRetention
    private var appendedSincePrune = 0

    public init(database: RickDatabase, retention: AuditRetention = AuditRetention()) {
        writer = database.writer
        self.retention = retention
    }

    public func setRetention(_ retention: AuditRetention) { self.retention = retention }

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

    static func installRetention(in db: Database) throws {
        try db.execute(sql: "CREATE TABLE audit_checkpoint (id INTEGER PRIMARY KEY CHECK (id = 1), through INTEGER NOT NULL, hash TEXT NOT NULL)")
        try db.execute(sql: "CREATE TRIGGER audit_checkpoint_forward_only BEFORE UPDATE ON audit_checkpoint WHEN NEW.through <= OLD.through BEGIN SELECT RAISE(ABORT, 'audit checkpoint only moves forward'); END")
        for event in ["INSERT", "UPDATE"] {
            try db.execute(sql: """
                CREATE TRIGGER audit_checkpoint_genuine_\(event.lowercased()) BEFORE \(event) ON audit_checkpoint
                WHEN NEW.hash IS NOT (SELECT hash FROM audit WHERE seq = NEW.through) OR NEW.through >= (SELECT MAX(seq) FROM audit)
                BEGIN SELECT RAISE(ABORT, 'audit checkpoint must name an existing row below the newest'); END
                """)
        }
        try db.execute(sql: "CREATE TRIGGER audit_checkpoint_keep BEFORE DELETE ON audit_checkpoint BEGIN SELECT RAISE(ABORT, 'audit checkpoint is kept'); END")
        try db.execute(sql: "DROP TRIGGER audit_no_delete")
        try db.execute(sql: "CREATE TRIGGER audit_no_delete BEFORE DELETE ON audit WHEN OLD.seq > COALESCE((SELECT through FROM audit_checkpoint), 0) BEGIN SELECT RAISE(ABORT, 'audit is append-only'); END")
    }

    /// O(log n): reads the newest hash through the primary key, then inserts. The write transaction serializes concurrent appends.
    @discardableResult
    public func append(_ entry: AuditEntry) async throws -> Int64 {
        let id = try await writer.shieldedWrite { db in
            let previous = try String.fetchOne(db, sql: "SELECT hash FROM audit ORDER BY seq DESC LIMIT 1") ?? Self.genesis
            let fields = Self.fields(entry)
            try db.execute(sql: """
                INSERT INTO audit (ts, phase, task_id, caller, tool, action, risk, summary, args_digest, decision, decided_by, result, outward, ref, undo, prev_hash, hash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: StatementArguments(Self.values(entry).map { $0?.databaseValue ?? .null } + [previous.databaseValue, Self.hash(previous, fields).databaseValue]))
            return db.lastInsertedRowID
        }
        appendedSincePrune += 1
        if appendedSincePrune >= 256 {
            appendedSincePrune = 0
            do { _ = try await enforceRetention() } catch { RickLog.error("Could not prune old audit rows: \(error.localizedDescription)") }
        }
        return id
    }

    /// Deletes the oldest rows beyond `keepRows` or older than `maxAge`, after recording where the chain was cut. Returns how many went.
    /// Both limits cut a prefix of `seq`, found by walking from the oldest row. The prefix is verified first and a broken one is kept as evidence, so this is O(deleted + log n).
    @discardableResult
    public func enforceRetention(now: Date = .now) async throws -> Int {
        let rules = retention
        return try await writer.shieldedWrite { db in
            guard let newest = try Int64.fetchOne(db, sql: "SELECT MAX(seq) FROM audit") else { return 0 }
            let cutoff = Self.millis(now.addingTimeInterval(-rules.maxAge))
            let firstKept = try Int64.fetchOne(db, sql: "SELECT seq FROM audit NOT INDEXED WHERE ts >= ? ORDER BY seq LIMIT 1", arguments: [cutoff]) ?? newest
            let wanted = min(max(newest - Int64(max(rules.keepRows, 1)), firstKept - 1), newest - 1)
            let cutThrough = try Int64.fetchOne(db, sql: "SELECT through FROM audit_checkpoint") ?? 0
            guard wanted > cutThrough, let last = try Row.fetchOne(db, sql: "SELECT seq, hash FROM audit WHERE seq <= ? ORDER BY seq DESC LIMIT 1", arguments: [wanted]),
                  (last["seq"] as Int64) > cutThrough else { return 0 }
            let prefix = try Self.chain(db, after: 0, through: last["seq"])
            guard prefix.brokenAt == nil else {
                RickLog.error("Audit rows were not pruned because the chain breaks at row \(prefix.brokenAt ?? 0): \(prefix.reason ?? "unknown")")
                return 0
            }
            try db.execute(sql: "INSERT INTO audit_checkpoint (id, through, hash) VALUES (1, ?, ?) ON CONFLICT (id) DO UPDATE SET through = excluded.through, hash = excluded.hash",
                           arguments: [last["seq"] as Int64, last["hash"] as String])
            try db.execute(sql: "DELETE FROM audit WHERE seq <= ?", arguments: [last["seq"] as Int64])
            return db.changesCount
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

    /// Recomputes every hash after row `after` (0 for the whole log), starting no earlier than the retention checkpoint. O(n) time, O(1) memory: rows stream from a cursor.
    /// A row that cannot be read, a changed field, a changed link or a gap in `seq` is reported at that row.
    public func verify(after: Int64 = 0) async throws -> AuditVerification {
        try await writer.shieldedRead { db in try Self.chain(db, after: after, through: .max) }
    }

    /// `verify` limited to rows at or below `through`, so retention can check exactly the rows it is about to remove.
    private static func chain(_ db: Database, after: Int64, through: Int64) throws -> AuditVerification {
        let cut = try Row.fetchOne(db, sql: "SELECT through, hash FROM audit_checkpoint").map { (through: $0["through"] as Int64, hash: $0["hash"] as String) }
        let start = max(after, cut?.through ?? 0)
        let anchor: String?
        if start == 0 { anchor = genesis }
        else if start == cut?.through { anchor = cut?.hash }
        else { anchor = try String.fetchOne(db, sql: "SELECT hash FROM audit WHERE seq = ?", arguments: [start]) }
        guard var expected = anchor else { return AuditVerification(rows: 0, brokenAt: start, reason: "Row \(start) is missing.") }
        if let cut, let oldest = try Int64.fetchOne(db, sql: "SELECT MIN(seq) FROM audit"), oldest <= cut.through {
            return AuditVerification(rows: 0, brokenAt: oldest, reason: "A row that retention removed is back.")
        }
        var count = 0, lastSeq = start
        let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM audit WHERE seq > ? AND seq <= ? ORDER BY seq", arguments: [start, through])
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
