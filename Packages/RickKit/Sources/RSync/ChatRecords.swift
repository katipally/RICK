import CloudKit
import CryptoKit
import Foundation
import GRDB
import RCore
import RHome
import RStore

extension CKRecord {
    /// The local primary key a record name stands for: the name without its type prefix.
    func localID(prefix: String) -> String { String(recordID.recordName.dropFirst(prefix.count)) }

    func take(_ key: String, from other: CKRecord) { setObject(other.object(forKey: key), forKey: key) }

    func differs(_ key: String, from other: CKRecord) -> Bool {
        switch (object(forKey: key), other.object(forKey: key)) {
        case (nil, nil): false
        case let (mine?, theirs?): !(mine as AnyObject).isEqual(theirs)
        default: true
        }
    }
}

private func encodeClocks(_ clocks: [String: Int]) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try? encoder.encode(clocks)
}

private func decodeClocks(_ record: CKRecord) -> [String: Int] {
    record.data("clocks").flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
}

/// `segment` rows as `Segment` records. The seven edited fields merge field by field on a millisecond clock; the rest are fixed when the segment is made.
/// A segment's counters and preview are derived and never sent; `ended_at` and `close_reason` belong to the device.
public struct SegmentCodec: RecordCodec {
    private static let prefix = "seg-"
    /// Record field, local column, and how the column reads.
    private static let fields: [(field: String, column: String)] = [
        ("title", "title"), ("summary", "summary"), ("pinnedFacts", "pinned_facts"), ("archived", "archived"), ("memory", "memory"), ("foldJson", "fold_json"), ("pinned", "pinned"),
    ]
    /// Set on the segment a message arrived for before its own record did; the real record replaces it.
    static let placeholder = "sync_pending"

    public init() {}
    public var type: SyncType { .segment }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM segment WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        record.set("sessionId", row["session_id"] as String)
        record.set("startedAt", row["started_at"] as Date)
        record.set("source", row["source"] as String)
        record.set("day", row["day"] as String?)
        record.set("side", (row["side"] as Bool) ? 1 : 0)
        record.set("parentId", row["parent_id"] as String?)
        record.set("title", row["title"] as String?)
        record.set("summary", row["summary"] as String?)
        record.set("pinnedFacts", (row["pinned_facts"] as String?).map { Data($0.utf8) })
        record.set("archived", (row["archived"] as Bool) ? 1 : 0)
        record.set("pinned", (row["pinned"] as Bool) ? 1 : 0)
        record.set("memory", row["memory"] as String?)
        record.set("foldJson", (row["fold_json"] as String?).map { Data($0.utf8) })
        record.set("clocks", encodeClocks(try SyncStore.clocks(of: key, in: db)))
        // The last writer, which breaks a tie between two equal clocks.
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let sessionID = record.string("sessionId"), let startedAt = record.date("startedAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix), key = SyncKey(.segment, record.recordID.recordName)
        let values: [String: (any DatabaseValueConvertible)?] = [
            "title": record.string("title"), "summary": record.string("summary"),
            "pinnedFacts": record.data("pinnedFacts").map { String(decoding: $0, as: UTF8.self) } ?? "[]",
            "archived": (record.int("archived") ?? 0) != 0, "pinned": (record.int("pinned") ?? 0) != 0, "memory": record.string("memory"),
            "foldJson": record.data("foldJson").map { String(decoding: $0, as: UTF8.self) },
        ]
        let remote = decodeClocks(record)
        let held = try Row.fetchOne(db, sql: "SELECT close_reason, session_id FROM segment WHERE id = ?", arguments: [id]).map { (closeReason: $0["close_reason"] as String?, session: $0["session_id"] as String) }
        try db.execute(sql: "INSERT OR IGNORE INTO session (id, created_at) VALUES (?, ?)", arguments: [sessionID, startedAt])
        if held == nil || held?.closeReason == Self.placeholder {
            // The immutable fields are written once; a placeholder is completed in place, so its messages keep their parent.
            var arguments: [(any DatabaseValueConvertible)?] = [sessionID, startedAt, record.string("source") ?? "notch", record.string("day"), (record.int("side") ?? 0) != 0, record.string("parentId")]
            arguments += Self.fields.map { values[$0.field] ?? nil }
            if let held {
                let columns = Self.fields.map { "\($0.column) = ?" }.joined(separator: ", ")
                try db.execute(sql: "UPDATE segment SET session_id = ?, started_at = ?, source = ?, day = ?, side = ?, parent_id = ?, \(columns), ended_at = NULL, close_reason = NULL WHERE id = ?",
                               arguments: StatementArguments(arguments + [id]))
                if held.session != sessionID {
                    try db.execute(sql: "DELETE FROM session WHERE id = ? AND NOT EXISTS (SELECT 1 FROM segment WHERE session_id = ?)", arguments: [held.session, held.session])
                }
            } else {
                try db.execute(sql: """
                    INSERT INTO segment (session_id, started_at, source, day, side, parent_id, \(Self.fields.map(\.column).joined(separator: ", ")), last_activity_at, id)
                    VALUES (\(databaseQuestionMarks(count: arguments.count)), ?, ?)
                    """, arguments: StatementArguments(arguments + [startedAt, id]))
            }
            try SyncStore.setClocks(remote, of: key, in: db)
            return .applied(touched: [id])
        }
        let local = try SyncStore.clocks(of: key, in: db), device = try SyncStore.deviceID(in: db)
        let remoteWinsTies = (record.string("originDevice") ?? "") > device
        var merged = local, changes: [String] = [], arguments: [(any DatabaseValueConvertible)?] = []
        for (field, column) in Self.fields {
            let theirs = remote[field] ?? 0, mine = local[field] ?? 0
            guard theirs > mine || (theirs == mine && remoteWinsTies) else { continue }
            changes.append("\(column) = ?")
            arguments.append(values[field] ?? nil)
            merged[field] = theirs
        }
        if !changes.isEmpty {
            try db.execute(sql: "UPDATE segment SET \(changes.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(arguments + [id]))
            try SyncStore.setClocks(merged, of: key, in: db)
        }
        return .applied(touched: [id])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        let id = String(key.name.dropFirst(Self.prefix.count))
        let session = try String.fetchOne(db, sql: "SELECT session_id FROM segment WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM segment WHERE id = ?", arguments: [id])
        if let session { try db.execute(sql: "DELETE FROM session WHERE id = ? AND NOT EXISTS (SELECT 1 FROM segment WHERE session_id = ?)", arguments: [session, session]) }
    }

    /// Per field, the larger clock wins and a tie goes to the larger device id. If every field the server holds is newer, the server copy is returned untouched and nothing is re-sent.
    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let mine = decodeClocks(local), theirs = decodeClocks(server)
        let localWinsTies = (local.string("originDevice") ?? "") > (server.string("originDevice") ?? "")
        var merged = theirs, won = false
        for (field, _) in Self.fields {
            let (ours, other) = (mine[field] ?? 0, theirs[field] ?? 0)
            guard ours > other || (ours == other && localWinsTies && local.differs(field, from: server)) else { continue }
            server.take(field, from: local)
            merged[field] = ours
            won = true
        }
        if won {
            server.set("clocks", encodeClocks(merged))
            server.set("originDevice", local.string("originDevice"))
        }
        return server
    }
}

/// `message` rows as `Message` records. Messages are written once by the device that made them; `content` and `context` are the exact stored text as bytes,
/// so a replay block reaches another device byte for byte and the model's prompt cache keeps matching. Only `active` can change from the other side, and only from 1 to 0,
/// and a reaction, which either device may place and which merges per actor on its own clock, and the person's rating, which is one value on one clock.
public struct MessageCodec: RecordCodec {
    private static let prefix = "msg-"
    /// The reply's `message_memory` rows ride in one small field; past this many bytes the tail is dropped.
    private static let memoryLimit = 4_096

    public init() {}
    public var type: SyncType { .message }

    private struct Memory: Codable {
        var f: String
        var t: String
        var r: Bool
    }

    /// One actor's reaction in `reactionsJson`, which maps actor to mark: the emoji (empty once cleared) and the millisecond it was set.
    private struct Mark: Codable {
        var e: String
        var t: Int

        func wins(over other: Mark) -> Bool { (t, e) > (other.t, other.e) }
    }

    private static func marks(_ data: Data?) -> [String: Mark] {
        data.flatMap { try? JSONDecoder().decode([String: Mark].self, from: $0) } ?? [:]
    }

    private static func encode(_ marks: [String: Mark]) -> Data? {
        guard !marks.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(marks)
    }

    /// The person's rating in `ratingJson`: -1, 0 (cleared) or 1, the short reason, and the millisecond it was set.
    private struct Rating: Codable {
        var v: Int
        var r: String?
        var t: Int

        func wins(over other: Rating) -> Bool { (t, v, r ?? "") > (other.t, other.v, other.r ?? "") }
    }

    private static func rating(_ data: Data?) -> Rating? {
        data.flatMap { try? JSONDecoder().decode(Rating.self, from: $0) }
    }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        try encode(key, into: record, in: db, link: false)
    }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database, link: Bool) throws -> EncodeOutcome {
        let id = String(key.name.dropFirst(Self.prefix.count))
        // Primary key lookup.
        guard let row = try Row.fetchOne(db, sql: "SELECT m.*, v.channel AS via FROM message m LEFT JOIN message_via v ON v.message_id = m.id WHERE m.id = ?", arguments: [id]) else { return .gone }
        guard (row["status"] as String) != "streaming" else { return .wait }
        let segment: String = row["segment_id"]
        // A message never points at a segment CloudKit does not have yet.
        guard try link || SyncStore.isSent(SyncKey(.segment, SyncName.segment(segment)), in: db) else { return .wait }
        let content = Data((row["content_json"] as String).utf8)
        record.set("segment", CKRecord.Reference(recordID: SyncKey(.segment, SyncName.segment(segment)).recordID, action: .deleteSelf))
        record.set("seq", row["seq"] as Int)
        record.set("role", row["role"] as String)
        record.set("kind", row["kind"] as String)
        record.set("status", row["status"] as String)
        record.set("content", content)
        record.set("contentSha", Data(SHA256.hash(data: content)))
        record.set("context", (row["context"] as String?).map { Data($0.utf8) })
        record.set("model", row["model"] as String?)
        record.set("provider", row["provider"] as String?)
        record.set("inputTokens", row["input_tokens"] as Int?)
        record.set("outputTokens", row["output_tokens"] as Int?)
        record.set("createdAt", row["created_at"] as Date)
        let active: Bool = row["active"]
        record.set("active", active ? 1 : 0)
        record.set("activeAt", active ? nil : Date.now)
        record.set("via", row["via"] as String?)
        record.set("memoryJson", try memoryJSON(of: id, in: db))
        record.set("reactionsJson", Self.encode(try reactionMarks(of: id, in: db)))
        record.set("ratingJson", try ratingMark(of: id, in: db).flatMap { try? JSONEncoder().encode($0) })
        record.set("replyToId", row["reply_to_id"] as String?)
        record.set("quickReplies", row["quick_replies"] as String?)
        record.set("runId", row["run_id"] as String?)
        // The link carries no change tag, so without this the receiver would not know whose copy it is and would overwrite its own.
        if record.recordChangeTag == nil || link { record.set("originDevice", try SyncStore.deviceID(in: db)) }
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    private func memoryJSON(of id: String, in db: Database) throws -> Data? {
        var used: [Memory] = []
        var size = 2
        let rows = try Row.fetchCursor(db, sql: "SELECT fact_id, text, recalled FROM message_memory WHERE message_id = ? ORDER BY rowid", arguments: [id])
        while let row = try rows.next() {
            let item = Memory(f: row["fact_id"], t: row["text"], r: row["recalled"])
            size += item.f.utf8.count + item.t.utf8.count + 24
            guard size <= Self.memoryLimit else { break }
            used.append(item)
        }
        guard !used.isEmpty else { return nil }
        return try? JSONEncoder().encode(used)
    }

    private func reactionMarks(of id: String, in db: Database) throws -> [String: Mark] {
        var marks: [String: Mark] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT actor, emoji, updated_at FROM message_reaction WHERE message_id = ?", arguments: [id]) {
            marks[row["actor"]] = Mark(e: row["emoji"], t: row["updated_at"])
        }
        return marks
    }

    private func ratingMark(of id: String, in db: Database) throws -> Rating? {
        try Row.fetchOne(db, sql: "SELECT value, reason, updated_at FROM message_rating WHERE message_id = ?", arguments: [id])
            .map { Rating(v: $0["value"], r: $0["reason"], t: $0["updated_at"]) }
    }

    /// The later rating wins and a tie goes to the larger value, so every device settles on the same one. O(1) statements.
    private func mergeRating(of id: String, record: CKRecord, in db: Database) throws {
        guard let mark = Self.rating(record.data("ratingJson")), (-1...1).contains(mark.v) else { return }
        try db.execute(sql: """
            INSERT INTO message_rating (message_id, value, reason, updated_at) VALUES (?, ?, ?, ?)
            ON CONFLICT (message_id) DO UPDATE SET value = excluded.value, reason = excluded.reason, updated_at = excluded.updated_at
            WHERE (excluded.updated_at, excluded.value, COALESCE(excluded.reason, '')) > (message_rating.updated_at, message_rating.value, COALESCE(message_rating.reason, ''))
            """, arguments: [id, mark.v, mark.r.map { String($0.prefix(MessageRating.reasonLimit)) }, mark.t])
    }

    /// Per actor, the later mark wins and a tie goes to the larger emoji, so every device settles on the same one. At most one row per actor, so O(1) statements.
    private func mergeReactions(of id: String, record: CKRecord, in db: Database) throws {
        for (actor, mark) in Self.marks(record.data("reactionsJson")) where ReactionActor(rawValue: actor) != nil && (mark.e.isEmpty || Reaction.emoji(mark.e) == mark.e) {
            try db.execute(sql: """
                INSERT INTO message_reaction (message_id, actor, emoji, updated_at) VALUES (?, ?, ?, ?)
                ON CONFLICT (message_id, actor) DO UPDATE SET emoji = excluded.emoji, updated_at = excluded.updated_at
                WHERE (excluded.updated_at, excluded.emoji) > (message_reaction.updated_at, message_reaction.emoji)
                """, arguments: [id, actor, mark.e, mark.t])
        }
    }

    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let content = record.data("content"), let parent = record.reference("segment"), let seq = record.int("seq"), let role = record.string("role"),
              let status = record.string("status"), let createdAt = record.date("createdAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix), segment = String(parent.recordID.recordName.dropFirst("seg-".count))
        guard record.data("contentSha").map({ Data(SHA256.hash(data: content)) == $0 }) ?? true, let json = String(validating: content, as: UTF8.self) else {
            RickLog.error("A message from iCloud did not match its checksum and was left out")
            return .ignored
        }
        let active = (record.int("active") ?? 1) != 0
        let context = record.data("context").flatMap { String(validating: $0, as: UTF8.self) }
        let device = try SyncStore.deviceID(in: db)
        if let held = try Row.fetchOne(db, sql: "SELECT active FROM message WHERE id = ?", arguments: [id]) {
            if record.string("originDevice") == device {
                // This device wrote it, so its own copy is current. Only a removal made elsewhere reaches it.
                if !active, held["active"] as Bool { try db.execute(sql: "UPDATE message SET active = 0 WHERE id = ?", arguments: [id]) }
                try mergeReactions(of: id, record: record, in: db)
                try mergeRating(of: id, record: record, in: db)
            } else {
                try db.execute(sql: """
                    UPDATE message SET status = ?, content_json = ?, model = ?, provider = ?, input_tokens = ?, output_tokens = ?, context = ?, run_id = ?, quick_replies = ?, active = active AND ? WHERE id = ?
                    """, arguments: [status, json, record.string("model"), record.string("provider"), record.int("inputTokens"), record.int("outputTokens"), context, record.string("runId"), record.string("quickReplies"), active, id])
                try replaceSideRows(of: id, record: record, json: json, in: db)
            }
            return .applied(touched: [segment])
        }
        try ensureSegment(segment, near: createdAt, in: db)
        var slot = seq
        // `message` is unique on (segment_id, seq). When two devices took the same slot, the later by (createdAt, id) moves to the end, which both devices decide alike.
        if let occupant = try Row.fetchOne(db, sql: "SELECT id, created_at FROM message WHERE segment_id = ? AND seq = ?", arguments: [segment, seq]) {
            let end = (try Int.fetchOne(db, sql: "SELECT MAX(seq) FROM message WHERE segment_id = ?", arguments: [segment]) ?? seq) + 1
            if (createdAt, id) < (occupant["created_at"] as Date, occupant["id"] as String) {
                try db.execute(sql: "UPDATE message SET seq = ? WHERE id = ?", arguments: [end, occupant["id"] as String])
            } else {
                slot = end
            }
            RickLog.notice("Two devices added message \(seq) to one conversation; the later one moved to \(slot)")
        }
        try db.execute(sql: """
            INSERT INTO message (id, segment_id, seq, role, status, content_json, run_id, model, provider, input_tokens, output_tokens, created_at, active, kind, context, reply_to_id, quick_replies)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id, segment, slot, role, status, json, record.string("runId"), record.string("model"), record.string("provider"), record.int("inputTokens"),
                             record.int("outputTokens"), createdAt, active, record.string("kind") ?? "chat", context, record.string("replyToId"), record.string("quickReplies")])
        try replaceSideRows(of: id, record: record, json: json, in: db)
        return .applied(touched: [segment])
    }

    /// The channel, the memory note, the reactions and the attachment references of a message, rebuilt from what arrived. Only this message's rows, indexed by message id.
    private func replaceSideRows(of id: String, record: CKRecord, json: String, in db: Database) throws {
        if let via = record.string("via") { try db.execute(sql: "INSERT OR REPLACE INTO message_via (message_id, channel) VALUES (?, ?)", arguments: [id, via]) }
        if let data = record.data("memoryJson"), let used = try? JSONDecoder().decode([Memory].self, from: data) {
            try db.execute(sql: "DELETE FROM message_memory WHERE message_id = ?", arguments: [id])
            for item in used { try db.execute(sql: "INSERT OR REPLACE INTO message_memory (message_id, fact_id, text, recalled) VALUES (?, ?, ?, ?)", arguments: [id, item.f, item.t, item.r]) }
        }
        try mergeReactions(of: id, record: record, in: db)
        try mergeRating(of: id, record: record, in: db)
        for file in SessionManager.attachmentFiles(inContent: json) { try db.execute(sql: "INSERT OR IGNORE INTO attachment_ref (message_id, file) VALUES (?, ?)", arguments: [id, file]) }
    }

    /// A message can arrive before the record of its conversation. A stand-in keeps the foreign key whole; it has no day, so it is never the main thread,
    /// and `ended_at` is set so launch recovery leaves it alone. `SegmentCodec.apply` completes it in place.
    private func ensureSegment(_ id: String, near date: Date, in db: Database) throws {
        guard try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM segment WHERE id = ?)", arguments: [id])! else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO session (id, created_at) VALUES (?, ?)", arguments: [id, date])
        try db.execute(sql: "INSERT INTO segment (id, session_id, started_at, ended_at, close_reason, last_activity_at) VALUES (?, ?, ?, ?, ?, ?)", arguments: [id, id, date, date, SegmentCodec.placeholder, date])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        let id = String(key.name.dropFirst(Self.prefix.count))
        guard let segment = try String.fetchOne(db, sql: "SELECT segment_id FROM message WHERE id = ?", arguments: [id]) else { return }
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [id])
        try SessionManager.refreshDerived([segment], in: db)
    }

    /// The device that wrote a message owns it, so its fields win; a removal made elsewhere stays removed.
    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let removedElsewhere = server.int("active") == 0
        var marks = Self.marks(server.data("reactionsJson"))
        for (actor, mark) in Self.marks(local.data("reactionsJson")) where marks[actor].map({ mark.wins(over: $0) }) ?? true { marks[actor] = mark }
        server.set("reactionsJson", Self.encode(marks))
        if let mine = Self.rating(local.data("ratingJson")), Self.rating(server.data("ratingJson")).map({ mine.wins(over: $0) }) ?? true { server.set("ratingJson", local.data("ratingJson")) }
        for key in local.allKeys() where key != "originDevice" && key != "schemaVersion" && key != "reactionsJson" && key != "ratingJson" && !(removedElsewhere && (key == "active" || key == "activeAt")) && local.differs(key, from: server) {
            server.take(key, from: local)
        }
        return server
    }
}
