import CryptoKit
import Foundation
import GRDB

/// What one hour of screen time yields once read: the summary and topics the model wrote, the apps that held the time, and the grounded items.
struct NewDigest: Sendable, Equatable {
    var start: Int64
    var summary: String
    var topics: [String]
    var apps: [DigestApp]
    var items: [DigestItem]
}

/// The closed segments that start in a window, ready to read, and the apps that held its time.
struct DigestWindowRead: Sendable, Equatable {
    /// A segment starting in the window may still be open, so its text is not final.
    var open = false
    var segments: [SourceSegment] = []
    var apps: [DigestApp] = []
}

extension TimelineStore {
    /// Digests cover fixed hours counted from the epoch, so a window is the same whenever it is read and a second read of it finds the first digest.
    static let digestWindow: Int64 = 3_600_000
    /// A normal segment with no text and no frame this recently may still be open; older than this it is closed or lost to a crash.
    static let openSlack: TimeInterval = 300
    /// Longest line kept from a frame's text.
    static let digestLine = 400
    /// Starts the line that holds what a segment's picture showed, so the model reads it as a description of the screen and not as text on it.
    static let captionPrefix = "Screenshot: "

    // MARK: Reading digests

    /// The digests whose hour overlaps `interval`, oldest first, each with its items. O(log D + k) through `start_ts`, since a window is one hour long.
    public func digests(in interval: DateInterval) async throws -> [ScreenDigest] {
        let (from, to) = (Self.millis(interval.start), Self.millis(interval.end))
        return try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM digests WHERE start_ts > ? AND start_ts < ? AND end_ts > ? ORDER BY start_ts", arguments: [from - Self.digestWindow, to, from]).map { row in
                let id: Int64 = row["id"]
                let items = try Row.fetchAll(db, sql: "SELECT * FROM digest_items WHERE digest_id = ? ORDER BY confidence DESC, id", arguments: [id]).map(Self.item)
                return ScreenDigest(id: id, start: Self.date(row["start_ts"]), end: Self.date(row["end_ts"]), summary: row["summary"], topics: Self.decode(row["topics"]),
                                    apps: Self.decode(row["apps"]), items: items)
            }
        }
    }

    /// Items whose quote was on screen at or after `since`, newest first, at most `limit`. An empty `kinds` means every kind. O(log I + k) through `digest_items_ts`.
    public func items(since: Date, kinds: Set<DigestItem.Kind> = [], minConfidence: Double = 0, limit: Int = 100) async throws -> [DigestItem] {
        let since = Self.millis(since), kinds = kinds.map(\.rawValue).sorted()
        return try await database.writer.read { db in
            let filter = kinds.isEmpty ? "" : " AND kind IN (\(databaseQuestionMarks(count: kinds.count)))"
            var arguments: StatementArguments = [since, minConfidence]
            arguments += StatementArguments(kinds)
            arguments += [max(limit, 1)]
            return try Row.fetchAll(db, sql: "SELECT * FROM digest_items WHERE ts >= ? AND confidence >= ?\(filter) ORDER BY ts DESC, id LIMIT ?", arguments: arguments).map(Self.item)
        }
    }

    private static func item(_ row: Row) -> DigestItem {
        DigestItem(id: row["id"], kind: DigestItem.Kind(rawValue: row["kind"]) ?? .other, text: row["text"], quote: row["quote"], confidence: row["confidence"],
                   due: (row["due_ts"] as Int64?).map(date), segmentID: row["segment_id"], frameID: row["frame_id"], bundleID: row["bundle_id"], appName: row["app_name"],
                   time: date(row["ts"]))
    }

    private static func decode<T: Decodable>(_ json: String) -> [T] { (try? JSONDecoder().decode([T].self, from: Data(json.utf8))) ?? [] }
    private static func encode<T: Encodable>(_ values: [T]) -> String { (try? JSONEncoder().encode(values)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]" }

    // MARK: Cursor

    /// The end of the last window the pass finished, nil before the first. O(1).
    func digestCursor() async throws -> Int64? {
        try await database.writer.read { try Int64.fetchOne($0, sql: "SELECT through_ts FROM digest_cursor WHERE id = 1") }
    }

    /// Moves the cursor forward, never back. O(1).
    func advanceDigestCursor(to end: Int64) async throws {
        try await database.writer.write { try Self.advance($0, to: end) }
    }

    private static func advance(_ db: Database, to end: Int64) throws {
        try db.execute(sql: "INSERT INTO digest_cursor (id, through_ts) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET through_ts = max(through_ts, excluded.through_ts)", arguments: [end])
    }

    /// The start of the first normal segment at or after `from`, nil when there is none. O(log S) through `segments_time`.
    func firstSegmentStart(from: Int64) async throws -> Int64? {
        try await database.writer.read { try Int64.fetchOne($0, sql: "SELECT min(start_ts) FROM segments WHERE start_ts >= ? AND kind = 'normal'", arguments: [from]) }
    }

    // MARK: Reading a window

    /// The segments starting in `[from, to)` that `allowed` accepts and that hold text or a caption, the longest first, with their text read until `maxCharacters` is used.
    /// Only text stored by the capture and captions the model wrote about its pictures are read, both redacted before they were written. Gaps never have frames, and a segment of an app or window the gate refuses is
    /// skipped whatever the capture did. `open` is set when a segment in the window may still be growing. O(log S + segments in the hour + characters read) through
    /// `segments_time` and `frames_segment`.
    func readDigestWindow(from: Int64, to: Int64, now: Date, maxCharacters: Int, perSegment: Int,
                          allowed: @escaping @Sendable (_ bundleID: String, _ appName: String, _ title: String) -> Bool) async throws -> DigestWindowRead {
        let openSince = Self.millis(now.addingTimeInterval(-Self.openSlack))
        return try await database.writer.read { db in
            var read = DigestWindowRead()
            read.open = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM segments WHERE kind = 'normal' AND start_ts >= ? AND start_ts < ? AND digest = '' AND end_ts >= ?)", arguments: [from, to, openSince]) ?? false
            guard !read.open else { return read }
            let rows = try Row.fetchAll(db, sql: "SELECT id, bundle_id, app_name, window_title, start_ts, end_ts, caption FROM segments WHERE kind = 'normal' AND start_ts >= ? AND start_ts < ? AND (digest <> '' OR caption <> '') ORDER BY start_ts, id", arguments: [from, to])
                .filter { allowed($0["bundle_id"], $0["app_name"], $0["window_title"]) }
            let span = { (row: Row) in max(0, (row["end_ts"] as Int64) - (row["start_ts"] as Int64)) }
            var seconds: [String: DigestApp] = [:]
            for row in rows {
                let bundle: String = row["bundle_id"]
                seconds[bundle, default: DigestApp(bundleID: bundle, name: row["app_name"], seconds: 0)].seconds += Int(span(row) / 1000)
            }
            read.apps = seconds.values.sorted { ($0.seconds, $1.bundleID) > ($1.seconds, $0.bundleID) }
            var left = maxCharacters
            var kept: [SourceSegment] = []
            for row in rows.sorted(by: { span($0) > span($1) }) where left > 0 {
                let segment = try Self.source(db, row: row, limit: min(perSegment, left))
                guard !segment.lines.isEmpty else { continue }
                left -= segment.lines.reduce(0) { $0 + $1.count + 1 }
                kept.append(segment)
            }
            read.segments = kept.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            return read
        }
    }

    private static func source(_ db: Database, row: Row, limit: Int) throws -> SourceSegment {
        let id: Int64 = row["id"]
        var seen = Set<String>(), lines: [String] = [], frames: [Int64] = [], times: [Int64] = [], size = 0
        if let caption: String = row["caption"], !caption.isEmpty, let frame = try middleFrame(db, segment: id, start: row["start_ts"], end: row["end_ts"]) {
            lines.append(captionPrefix + caption)
            frames.append(frame["id"])
            times.append(frame["ts"])
            size += lines[0].count + 1
        }
        let cursor = try Row.fetchCursor(db, sql: "SELECT id, ts, text FROM frames WHERE segment_id = ? AND text IS NOT NULL ORDER BY ts, id", arguments: [id])
        while size < limit, let frame = try cursor.next() {
            for raw in (frame["text"] as String).split(whereSeparator: \.isNewline) where size < limit {
                let line = String(DigestGrounding.collapse(String(raw)).prefix(digestLine))
                guard !line.isEmpty, seen.insert(line).inserted else { continue }
                lines.append(line)
                frames.append(frame["id"])
                times.append(frame["ts"])
                size += line.count + 1
            }
        }
        return SourceSegment(id: id, bundleID: row["bundle_id"], appName: row["app_name"], windowTitle: row["window_title"], start: date(row["start_ts"]), end: date(row["end_ts"]),
                             lines: lines, frames: frames, times: times)
    }

    // MARK: Writing

    /// Stores a digest, its items and the cursor move in one transaction. Returns the items stored, or nil when that hour already has a digest (nothing changes then
    /// but the cursor), so reading the same hour twice never doubles anything. O(items).
    func saveDigest(_ digest: NewDigest, created: Date) async throws -> [DigestItem]? {
        try await database.writer.write { db in
            try Self.advance(db, to: digest.start + Self.digestWindow)
            let search = ([digest.summary] + digest.topics + digest.items.map(\.text)).joined(separator: "\n")
            try db.execute(sql: """
                INSERT INTO digests (start_ts, end_ts, created_ts, summary, topics, apps, search_text) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (start_ts) DO NOTHING
                """, arguments: [digest.start, digest.start + Self.digestWindow, Self.millis(created), digest.summary, Self.encode(digest.topics), Self.encode(digest.apps), search])
            guard db.changesCount == 1 else { return nil }
            let id = db.lastInsertedRowID
            for item in digest.items {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO digest_items (id, digest_id, kind, text, quote, confidence, due_ts, segment_id, frame_id, bundle_id, app_name, ts)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [item.id, id, item.kind.rawValue, item.text, item.quote, item.confidence, item.due.map(Self.millis), item.segmentID, item.frameID, item.bundleID, item.appName, Self.millis(item.time)])
            }
            return digest.items
        }
    }

    /// The stable id of an item: the same hour, kind and words always give the same one.
    static func itemID(window: Int64, kind: DigestItem.Kind, text: String) -> String {
        let key = text.lowercased().filter { $0.isLetter || $0.isNumber }
        return SHA256.hash(data: Data("\(window)|\(kind.rawValue)|\(key)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Deleting

    /// Drops the digests whose hour overlaps `[from, to)`, with their items and search rows. A digest summarizes the whole hour, so a deletion inside it takes the hour.
    /// O(log D + k) through `start_ts`.
    static func dropDigests(_ db: Database, from: Int64, to: Int64) throws -> Int {
        try db.execute(sql: "DELETE FROM digests WHERE start_ts > ? AND start_ts < ? AND end_ts > ?", arguments: [from - digestWindow, to, from])
        return db.changesCount
    }

    /// Drops the digests that end before `cutoff` and the items from before it, which may sit in a digest that straddles it. O(log D + k) through `start_ts` and `digest_items_ts`.
    static func dropExpiredDigests(_ db: Database, cutoff: Int64) throws -> Int {
        try db.execute(sql: "DELETE FROM digests WHERE start_ts < ?1 AND end_ts <= ?1", arguments: [cutoff])
        let dropped = db.changesCount
        try db.execute(sql: "DELETE FROM digest_items WHERE ts < ?", arguments: [cutoff])
        return dropped
    }
}
