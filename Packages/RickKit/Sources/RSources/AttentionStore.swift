import Foundation
import GRDB
import RHome

/// Something in Mail, Messages or Calendar that may need the person soon: a reply they owe, a meeting to prepare for, two meetings that overlap.
/// A matter keeps one key for as long as it is the same thing, and its `revision` moves when the evidence under it changes, so it is told at most once per revision.
public struct AttentionMatter: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case reply, prep, conflict }
    public enum State: String, Sendable {
        /// Seen, waiting out its age or its judge. `open`: worth telling. `nudged`: told. The rest are over, and only fresh evidence reopens them.
        case candidate, open, nudged, done, resolved, dismissed, expired
        public var isLive: Bool { self == .candidate || self == .open || self == .nudged }
    }
    /// Why the evidence moved. `deadlineMoved` alone never reopens a matter that is over.
    public enum Change: String, Sendable { case newInbound, conditionChanged, deadlineMoved }

    public var key: String
    public var kind: Kind
    public var origin: PersonalOrigin
    /// What the key rests on: a chat, a mail conversation or normalized subject, or a calendar event.
    public var ref: String
    public var personKey: String?
    /// At most `titleLimit` characters. For a reply it is who is waiting, for a meeting its name.
    public var title: String
    /// At most `summaryLimit` characters of the evidence. A meeting keeps its attendees on the first line and its notes after.
    public var summary: String
    public var state: State
    public var revision: Int
    public var evidenceSig: String
    public var judgedSig: String?
    public var score: Double
    public var due: Date?
    public var nextCheck: Date
    public var first: Date
    public var last: Date
    public var notifiedRevision: Int
    public var notifiedAt: Date?
    public var change: Change?

    public var id: String { key }
    public static let titleLimit = 120, summaryLimit = 300
}

/// A calendar event reduced to what attention reads. Built by the app from EventKit.
public struct AttentionEvent: Sendable, Equatable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var attendees: [String]
    public var hasLink: Bool
    /// Blocks the person's time: not free, declined or cancelled.
    public var busy: Bool
    public var notes: String
    public init(id: String, title: String, start: Date, end: Date, allDay: Bool = false, attendees: [String] = [], hasLink: Bool = false, busy: Bool = true, notes: String = "") {
        self.id = id; self.title = title; self.start = start; self.end = end; self.allDay = allDay; self.attendees = attendees; self.hasLink = hasLink; self.busy = busy; self.notes = notes
    }
}

/// A text the person sent, which the app reads for a promise.
public struct AttentionOutgoing: Sendable, Equatable {
    public var chat: String
    public var at: Date
    public var text: String
}

/// The matters, kept in `sources.sqlite` beside the indexes they come from. Every read here is a bounded index read: nothing walks a source that has nothing new.
public struct AttentionStore: Sendable {
    /// A reply is over after this long without news.
    static let lifetime: TimeInterval = 7 * 86_400
    /// What the code alone may score a reply, so only a judge can lift one past what a calm volume shows.
    public static let unjudgedCeiling = 0.65
    /// A reply is not owed until the person has had this long to answer.
    static let grace: TimeInterval = 2 * 3_600
    /// Most rows one scan reads, so a huge inbox costs the same as a small one.
    static let scanLimit = 200
    private static let columns = "key, kind, origin, ref, person_key, title, summary, state, revision, evidence_sig, judged_sig, score, due_ts, next_check, first_ts, last_ts, notified_rev, notified_ts, material_change"
    private static let live = "('candidate', 'open', 'nudged')"

    let database: SourceDatabase
    public init(database: SourceDatabase) { self.database = database }

    // MARK: Scanning

    /// Reads what the index for `origin` gained since the last scan into matters, and closes the ones the person has since answered. Nothing new: one read of the newest row id.
    /// O(new rows, at most `scanLimit`, each with an indexed probe). Returns how many matters changed.
    @discardableResult
    public func scan(_ origin: PersonalOrigin, now: Date = .now) async throws -> Int {
        guard origin == .messages || origin == .mail else { return 0 }
        return try await database.writer.write { db in
            let found = origin == .messages ? try AttentionScan.messages(db, now: now) : try AttentionScan.mail(db, now: now)
            guard let found else { return 0 }
            var changed = 0
            for finding in found.findings where try Self.upsert(finding, db, now: now) { changed += 1 }
            for resolution in found.resolutions { changed += try Self.close(resolution, db) }
            try SourceDatabase.setCursor(db, "attention:" + origin.rawValue, found.cursor)
            return changed
        }
    }

    /// The events of the next two days as prep and conflict matters. A matter whose event is gone, moved out of the window or declined is resolved.
    /// O(n log n) for n events. Returns how many matters changed.
    @discardableResult
    public func applyCalendar(_ events: [AttentionEvent], now: Date = .now) async throws -> Int {
        let findings = AttentionScan.calendar(events, now: now)
        let seen = Set(findings.map(\.key))
        return try await database.writer.write { db in
            var changed = 0
            for finding in findings where try Self.upsert(finding, db, now: now) { changed += 1 }
            let gone = try Row.fetchAll(db, sql: "SELECT key FROM attention_matters WHERE origin = 'calendar' AND state IN \(Self.live) AND due_ts > ? AND due_ts <= ?",
                                        arguments: [SourceDatabase.seconds(now), SourceDatabase.seconds(now.addingTimeInterval(AttentionScan.horizon))]).compactMap { $0["key"] as String? }.filter { !seen.contains($0) }
            for key in gone { try db.execute(sql: "UPDATE attention_matters SET state = 'resolved' WHERE key = ?", arguments: [key]); changed += 1 }
            return changed
        }
    }

    /// The texts the person sent since the last call, oldest first, for the app to read for promises. At most `scanLimit`. The first call looks back a day.
    public func outgoingTexts(now: Date = .now) async throws -> [AttentionOutgoing] {
        try await database.writer.write { db in
            let top = try Int64.fetchOne(db, sql: "SELECT coalesce(max(id), 0) FROM messages") ?? 0
            let known = try Int64.fetchOne(db, sql: "SELECT value FROM cursors WHERE key = 'attention:commit'")
            let after = try known ?? Int64.fetchOne(db, sql: "SELECT min(id) - 1 FROM messages WHERE ts >= ?", arguments: [SourceDatabase.seconds(now.addingTimeInterval(-86_400))]) ?? top
            guard after < top else {
                if known == nil { try SourceDatabase.setCursor(db, "attention:commit", top) }
                return []
            }
            let rows = try Row.fetchAll(db, sql: "SELECT id, ts, chat, text FROM messages WHERE id > ? AND from_me = 1 AND length(text) >= 12 ORDER BY id LIMIT ?", arguments: [after, Self.scanLimit])
            try SourceDatabase.setCursor(db, "attention:commit", rows.count == Self.scanLimit ? rows.last?["id"] ?? top : top)
            return rows.compactMap { row in
                row.readable("sent message") { AttentionOutgoing(chat: try $0.decode(forColumn: "chat"), at: SourceDatabase.date(try $0.decode(forColumn: "ts")), text: try $0.decode(forColumn: "text")) }
            }
        }
    }

    // MARK: Reading

    /// Matters whose time has come, soonest first, at most `limit`. O(log n + due) on `attention_due`.
    public func due(now: Date = .now, limit: Int = 12) async throws -> [AttentionMatter] {
        try await read("SELECT \(Self.columns) FROM attention_matters WHERE state IN \(Self.live) AND next_check <= ? ORDER BY next_check LIMIT ?", [SourceDatabase.seconds(now), limit])
    }

    /// When the earliest live matter comes due, nil when none waits.
    public func nextCheck() async throws -> Date? {
        try await database.writer.read { db in try Int64.fetchOne(db, sql: "SELECT min(next_check) FROM attention_matters WHERE state IN \(Self.live)").map(SourceDatabase.date) }
    }

    public func matters(_ keys: [String]) async throws -> [AttentionMatter] {
        guard !keys.isEmpty else { return [] }
        return try await read("SELECT \(Self.columns) FROM attention_matters WHERE key IN (\(keys.map { _ in "?" }.joined(separator: ", ")))", StatementArguments(keys))
    }

    /// How many matters of `kind` were told since `date`, which is what the day's caps count.
    public func toldCount(_ kind: AttentionMatter.Kind, since date: Date) async throws -> Int {
        try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM attention_matters WHERE kind = ? AND notified_ts >= ?", arguments: [kind.rawValue, SourceDatabase.seconds(date)]) ?? 0 }
    }

    /// Whether the person still owes the answer, from the index as it is now. A reply the person has since written, or whose rows were removed, is not owed. Prep and conflicts are kept current by `applyCalendar`.
    public func stillOwed(_ matter: AttentionMatter) async throws -> Bool {
        guard matter.kind == .reply else { return true }
        return try await database.writer.read { db in
            switch matter.origin {
            case .messages:
                return try Int.fetchOne(db, sql: "SELECT from_me FROM messages WHERE chat = ? ORDER BY ts DESC, id DESC LIMIT 1", arguments: [matter.ref]) == 0
            case .mail: return (try AttentionScan.lastSent(db, ref: matter.ref) ?? 0) <= SourceDatabase.seconds(matter.last)
            default: return true
            }
        }
    }

    private func read(_ sql: String, _ arguments: StatementArguments) async throws -> [AttentionMatter] {
        try await database.writer.read { db in try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap { row in row.readable("attention matter", Self.matter) } }
    }

    // MARK: Moving

    /// The judge's word on the evidence it was shown (`sig` nil when none judged it and the code's own score stands): a reply that is not owed ends, any other opens, ready to be told.
    public func settle(_ key: String, sig: String?, score: Double, owed: Bool, now: Date = .now) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE attention_matters SET state = ?, judged_sig = ?, score = ?, next_check = ? WHERE key = ? AND state IN ('candidate', 'open')",
                           arguments: [owed ? "open" : "resolved", sig, score, SourceDatabase.seconds(now), key])
        }
    }

    /// Ends a live matter as `state`, or reopens nothing: a matter already over stays as it was. True when it changed.
    @discardableResult
    public func end(_ key: String, as state: AttentionMatter.State) async throws -> Bool {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE attention_matters SET state = ? WHERE key = ? AND state IN \(Self.live)", arguments: [state.rawValue, key])
            return db.changesCount > 0
        }
    }

    /// The matter was told at `revision`: it waits, quietly, until it is over.
    public func told(_ key: String, revision: Int, now: Date = .now) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE attention_matters SET state = 'nudged', notified_rev = ?, notified_ts = ?, next_check = coalesce(due_ts, last_ts + ?) WHERE key = ? AND state IN ('open', 'nudged')",
                           arguments: [revision, SourceDatabase.seconds(now), Int64(Self.lifetime), key])
        }
    }

    public func postpone(_ key: String, until date: Date) async throws {
        try await database.writer.write { db in try db.execute(sql: "UPDATE attention_matters SET next_check = ? WHERE key = ? AND state IN \(Self.live)", arguments: [SourceDatabase.seconds(date), key]) }
    }

    /// Ends what has run out: a reply a week past its last news, a meeting or conflict that has started. O(log n + rows ended).
    @discardableResult
    public func expire(now: Date = .now) async throws -> Int {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE attention_matters SET state = 'expired' WHERE state IN \(Self.live) AND ((kind = 'reply' AND last_ts < ?) OR (kind != 'reply' AND due_ts <= ?))",
                           arguments: [SourceDatabase.seconds(now.addingTimeInterval(-Self.lifetime)), SourceDatabase.seconds(now)])
            return db.changesCount
        }
    }

    /// Model calls made on the local day `day`, any number that changes daily.
    public func judgeCalls(day: Int) async throws -> Int {
        try await database.writer.read { db in
            try Int64.fetchOne(db, sql: "SELECT value FROM cursors WHERE key = 'attention:day'") == Int64(day) ? Int(try Int64.fetchOne(db, sql: "SELECT value FROM cursors WHERE key = 'attention:calls'") ?? 0) : 0
        }
    }

    public func countJudgeCall(day: Int) async throws {
        let used = try await judgeCalls(day: day)
        try await database.writer.write { db in
            try SourceDatabase.setCursor(db, "attention:day", Int64(day))
            try SourceDatabase.setCursor(db, "attention:calls", Int64(used + 1))
        }
    }

    // MARK: Upserting

    /// New evidence under a known key moves its revision. One that is over reopens only for a new message or a changed condition, never for a moved time alone. True when the row changed.
    static func upsert(_ f: AttentionFinding, _ db: Database, now: Date) throws -> Bool {
        let at = SourceDatabase.seconds(f.at), check = SourceDatabase.seconds(f.nextCheck), due = f.due.map(SourceDatabase.seconds)
        let title = String(f.title.prefix(AttentionMatter.titleLimit)), summary = String(f.summary.prefix(AttentionMatter.summaryLimit))
        guard let old = try Row.fetchOne(db, sql: "SELECT state, evidence_sig, due_ts FROM attention_matters WHERE key = ?", arguments: [f.key]) else {
            try db.execute(sql: """
                INSERT INTO attention_matters (key, kind, origin, ref, person_key, title, summary, state, revision, evidence_sig, score, due_ts, next_check, first_ts, last_ts)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?)
                """, arguments: [f.key, f.kind.rawValue, f.origin.rawValue, f.ref, f.personKey, title, summary, f.opens ? "open" : "candidate", f.evidenceSig, f.score, due, check, at, at])
            return true
        }
        guard (old["evidence_sig"] as String?) != f.evidenceSig else { return false }
        let change = f.change ?? ((old["due_ts"] as Int64?) != due ? .deadlineMoved : .conditionChanged)
        let state = AttentionMatter.State(rawValue: old["state"] ?? "") ?? .expired
        let reopens = change != .deadlineMoved
        let moved: String = switch state {
        case .candidate, .open: state.rawValue
        case .nudged: "open"
        default: reopens ? (f.opens ? "open" : "candidate") : state.rawValue
        }
        try db.execute(sql: """
            UPDATE attention_matters SET title = ?, summary = ?, state = ?, revision = revision + 1, evidence_sig = ?, score = ?, due_ts = ?, next_check = ?, last_ts = ?, material_change = ?
            WHERE key = ?
            """, arguments: [title, summary, moved, f.evidenceSig, f.score, due, check, at, change.rawValue, f.key])
        return true
    }

    /// Ends the live matters of `origin` on `ref` whose evidence is no newer than the answer.
    private static func close(_ r: AttentionScan.Resolution, _ db: Database) throws -> Int {
        try db.execute(sql: "UPDATE attention_matters SET state = 'resolved' WHERE origin = ? AND ref = ? AND kind = 'reply' AND state IN \(live) AND last_ts <= ?", arguments: [r.origin.rawValue, r.ref, r.upTo])
        return db.changesCount
    }

    private static func matter(_ row: Row) throws -> AttentionMatter {
        guard let kind = AttentionMatter.Kind(rawValue: try row.decode(forColumn: "kind")), let origin = PersonalOrigin(rawValue: try row.decode(forColumn: "origin")),
              let state = AttentionMatter.State(rawValue: try row.decode(forColumn: "state")) else { throw DatabaseError(message: "unknown matter") }
        return AttentionMatter(key: try row.decode(forColumn: "key"), kind: kind, origin: origin, ref: try row.decode(forColumn: "ref"), personKey: try row.decode(forColumn: "person_key"),
                               title: try row.decode(forColumn: "title"), summary: try row.decode(forColumn: "summary"), state: state, revision: try row.decode(forColumn: "revision"),
                               evidenceSig: try row.decode(forColumn: "evidence_sig"), judgedSig: try row.decode(forColumn: "judged_sig"), score: try row.decode(forColumn: "score"),
                               due: (try row.decode(forColumn: "due_ts") as Int64?).map(SourceDatabase.date), nextCheck: SourceDatabase.date(try row.decode(forColumn: "next_check")),
                               first: SourceDatabase.date(try row.decode(forColumn: "first_ts")), last: SourceDatabase.date(try row.decode(forColumn: "last_ts")),
                               notifiedRevision: try row.decode(forColumn: "notified_rev"), notifiedAt: (try row.decode(forColumn: "notified_ts") as Int64?).map(SourceDatabase.date),
                               change: (try row.decode(forColumn: "material_change") as String?).flatMap(AttentionMatter.Change.init))
    }
}
