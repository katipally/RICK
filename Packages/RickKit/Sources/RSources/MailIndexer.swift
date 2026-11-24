import Foundation
import GRDB
import RHome

/// Mail's envelope index: sender, subject, date and mailbox, never a body. Read-only in place, by row id. Needs Full Disk Access.
struct MailIndexer: Sendable {
    static let batch = 2_000
    static let batchesPerPass = 10

    let database: SourceDatabase
    let graph: PersonalGraph?
    let redactor: Redactor

    /// The newest `~/Library/Mail/V<n>/MailData/Envelope Index`, nil when Mail has no data here.
    static func index(home: URL = .homeDirectory) -> URL? {
        let mail = home.appendingPathComponent("Library/Mail")
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: mail.path)) ?? []).compactMap { name -> (Int, String)? in
            guard name.hasPrefix("V"), let number = Int(name.dropFirst()) else { return nil }
            return (number, name)
        }
        return versions.sorted { $0.0 > $1.0 }.lazy.map { mail.appendingPathComponent($0.1).appendingPathComponent("MailData/Envelope Index") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    @discardableResult
    func run(index file: URL, since cutoff: Date) async throws -> Int {
        let source = try SQLiteAccess.readOnly(file)
        let floor = SourceDatabase.seconds(cutoff)
        var after: Int64
        if let known = try await database.cursor("mail") { after = known }
        else { after = try await source.read { try Int64.fetchOne($0, sql: "SELECT coalesce(max(ROWID), 0) FROM messages WHERE date_received < ?", arguments: [floor]) ?? 0 } }
        let threaded = try await source.read { db in try Row.fetchAll(db, sql: "PRAGMA table_info(messages)").contains { ($0["name"] as String?) == "conversation_id" } }
        let conversation = threaded ? "nullif(m.conversation_id, 0)" : "NULL"
        var stored = 0
        for _ in 0..<Self.batchesPerPass {
            try Task.checkCancellation()
            let scan = try await source.read { [after] db in
                try SourceScan(Row.fetchCursor(db, sql: """
                    SELECT m.ROWID AS id, m.date_received AS ts, coalesce(a.address, '') AS sender, coalesce(a.comment, '') AS name, coalesce(s.subject, '') AS subject, coalesce(b.url, '') AS mailbox, \(conversation) AS conversation
                    FROM messages m LEFT JOIN subjects s ON s.ROWID = m.subject LEFT JOIN addresses a ON a.ROWID = m.sender LEFT JOIN mailboxes b ON b.ROWID = m.mailbox
                    WHERE m.ROWID > ? AND m.deleted = 0 ORDER BY m.ROWID LIMIT ?
                    """, arguments: [after, Self.batch]), "mail envelope") { row in
                    Envelope(id: try row.decode(forColumn: "id"), at: try row.decode(forColumn: "ts"), sender: try row.decode(forColumn: "sender"), name: try row.decode(forColumn: "name"),
                             subject: try row.decode(forColumn: "subject"), mailbox: try row.decode(forColumn: "mailbox"), conversation: try row.decode(forColumn: "conversation"))
                }
            }
            guard let last = scan.lastID else { break }
            var tally: [String: (name: String, count: Int, last: Int64)] = [:]
            let kept = scan.items.filter { $0.at >= floor }.map { envelope in
                var redacted = envelope
                redacted.subject = redactor.redact(String(envelope.subject.prefix(300)))
                redacted.mailbox = URL(string: envelope.mailbox)?.lastPathComponent.removingPercentEncoding ?? ""
                return redacted
            }
            try await database.writer.write { [kept] db in
                for envelope in kept {
                    try db.cachedStatement(sql: "INSERT OR IGNORE INTO mail (id, ts, sender, subject, mailbox, conversation_id) VALUES (?, ?, ?, ?, ?, ?)")
                        .execute(arguments: [envelope.id, envelope.at, envelope.sender, envelope.subject, envelope.mailbox, envelope.conversation])
                }
                try SourceDatabase.setCursor(db, "mail", last)
            }
            for envelope in kept {
                guard let key = Identifier.key(envelope.sender) else { continue }
                let seen = tally[key] ?? (envelope.name, 0, 0)
                tally[key] = (seen.name.isEmpty ? envelope.name : seen.name, seen.count + 1, max(seen.last, envelope.at))
            }
            try await graph?.record(tally.map { key, seen in
                [Mention(kind: .person, key: key, name: seen.name.isEmpty ? key.replacing("mail:", with: "") : seen.name, origin: .mail, at: SourceDatabase.date(seen.last), weight: seen.count)]
            })
            after = last
            stored += kept.count
        }
        return stored
    }

    private struct Envelope: Sendable {
        var id: Int64
        var at: Int64
        var sender: String
        var name: String
        var subject: String
        var mailbox: String
        var conversation: Int64?
    }
}
