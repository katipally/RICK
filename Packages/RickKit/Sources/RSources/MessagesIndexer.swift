import Foundation
import GRDB
import RHome

/// Messages from `chat.db`, opened read-only in place and read by row id: text, who, which chat and when. Needs Full Disk Access.
struct MessagesIndexer: Sendable {
    static var url: URL { URL.homeDirectory.appendingPathComponent("Library/Messages/chat.db") }
    static let batch = 1_000
    /// Batches one pass reads before it hands the thread back, so a first run over a long history never holds the index for minutes.
    static let batchesPerPass = 20
    static let textLimit = 2_000

    let database: SourceDatabase
    let graph: PersonalGraph?
    let redactor: Redactor

    @discardableResult
    func run(since cutoff: Date) async throws -> Int {
        let source = try SQLiteAccess.readOnly(Self.url)
        let floorNanos = (SourceDatabase.seconds(cutoff) - SQLiteAccess.cocoaEpoch) * 1_000_000_000
        var after: Int64
        // A cursor past the newest row means chat.db was rebuilt or emptied, so the cursor is rederived instead of waiting for ids to catch up.
        let newest = try await source.read { try Int64.fetchOne($0, sql: "SELECT coalesce(max(ROWID), 0) FROM message") ?? 0 }
        if let known = try await database.cursor("messages"), known <= newest { after = known }
        else { after = try await source.read { try Int64.fetchOne($0, sql: "SELECT coalesce(max(ROWID), 0) FROM message WHERE date < ?", arguments: [floorNanos]) ?? 0 } }
        let floorSeconds = SourceDatabase.seconds(cutoff)
        var stored = 0
        for _ in 0..<Self.batchesPerPass {
            try Task.checkCancellation()
            let scan = try await source.read { [after] db in
                try SourceScan(Row.fetchCursor(db, sql: """
                    SELECT m.ROWID AS id, m.text, substr(m.attributedBody, 1, \(AttributedBodyText.window)) AS attributedBody, m.date, m.is_from_me, coalesce(h.id, '') AS handle,
                           coalesce((SELECT coalesce(nullif(c.display_name, ''), c.chat_identifier) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE j.message_id = m.ROWID LIMIT 1), '') AS chat
                    FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
                    WHERE m.ROWID > ? AND coalesce(m.associated_message_type, 0) = 0 ORDER BY m.ROWID LIMIT ?
                    """, arguments: [after, Self.batch]), "message", Message.init)
            }
            guard let last = scan.lastID else { break }
            var tally: [String: (handle: String, count: Int, last: Int64)] = [:]
            var kept: [Message] = []
            for var message in scan.items {
                guard message.at >= floorSeconds, let text = message.words else { continue }
                message.words = redactor.redact(String(text.prefix(Self.textLimit)))
                kept.append(message)
                if let key = Identifier.key(message.handle) {
                    let seen = tally[key] ?? (message.handle, 0, 0)
                    tally[key] = (message.handle, seen.count + 1, max(seen.last, message.at))
                }
            }
            try await database.writer.write { [kept] db in
                for message in kept {
                    try db.cachedStatement(sql: "INSERT OR IGNORE INTO messages (id, ts, handle, chat, from_me, text) VALUES (?, ?, ?, ?, ?, ?)").execute(
                                   arguments: [message.id, message.at, message.handle, message.chat, message.fromMe, message.words ?? ""])
                }
                try SourceDatabase.setCursor(db, "messages", last)
            }
            try await graph?.record(tally.map { key, seen in
                [Mention(kind: .person, key: key, name: seen.handle, origin: .messages, at: SourceDatabase.date(seen.last), weight: seen.count)]
            })
            after = last
            stored += kept.count
        }
        return stored
    }

    private struct Message: Sendable {
        var id: Int64
        var at: Int64
        var handle: String
        var chat: String
        var fromMe: Bool
        /// The message's words: the `text` column, or for a message macOS stores only as an archived attributed string, the string inside it. Nil for a picture or reaction with no words.
        var words: String?

        init(_ row: Row) throws {
            let (raw, plain, archived): (Int64, String?, Data?) = (try row.decode(forColumn: "date"), try row.decode(forColumn: "text"), try row.decode(forColumn: "attributedBody"))
            id = try row.decode(forColumn: "id")
            at = (raw > 1_000_000_000_000 ? raw / 1_000_000_000 : raw) + SQLiteAccess.cocoaEpoch
            handle = try row.decode(forColumn: "handle")
            chat = try row.decode(forColumn: "chat")
            fromMe = try row.decode(forColumn: "is_from_me")
            let text = plain.flatMap { $0.isEmpty ? nil : $0 } ?? archived.flatMap(AttributedBodyText.decode)
            let trimmed = text?.replacing("\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            words = trimmed?.isEmpty == false ? trimmed : nil
        }
    }
}

/// Reads the plain string out of the typedstream that macOS 13 and later keep in `message.attributedBody`. The archive holds the class name `NSString`, a few bytes
/// of header, the tag `+`, then the length (one byte, or 0x81 and two bytes, or 0x82 and four, little endian) and the UTF-8 text. One scan, O(size) over at most `window` bytes, which the query already cut with `substr`, so a large archive is never read whole.
enum AttributedBodyText {
    /// The text is cut to `MessagesIndexer.textLimit` characters, at most four bytes each, so nothing past this much of a large archive (link previews, styling runs) is copied.
    static let window = MessagesIndexer.textLimit * 4 + 64

    static func decode(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(window)), marker = Array("NSString".utf8)
        guard bytes.count > marker.count, let at = bytes.indices.dropLast(marker.count).first(where: { bytes[$0..<$0 + marker.count].elementsEqual(marker) }) else { return nil }
        var i = at + marker.count
        guard let tag = bytes[i..<min(i + 16, bytes.count)].firstIndex(of: 0x2B) else { return nil }
        i = tag + 1
        guard i < bytes.count else { return nil }
        var length = Int(bytes[i])
        i += 1
        if length == 0x81 || length == 0x82 {
            let width = length == 0x81 ? 2 : 4
            guard i + width <= bytes.count else { return nil }
            length = (0..<width).reduce(0) { $0 | Int(bytes[i + $1]) << (8 * $1) }
            i += width
        }
        let truncated = data.count >= window
        guard length > 0, i < bytes.count, truncated || i + length <= bytes.count else { return nil }
        return String(decoding: bytes[i..<min(i + length, bytes.count)], as: UTF8.self)
    }
}
