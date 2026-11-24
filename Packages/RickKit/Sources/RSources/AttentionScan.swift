import Foundation
import GRDB
import RHome

/// One thing a scan found, before it is a matter.
struct AttentionFinding: Sendable, Equatable {
    var key: String
    var kind: AttentionMatter.Kind
    var origin: PersonalOrigin
    var ref: String
    var personKey: String?
    var title: String
    var summary: String
    var evidenceSig: String
    /// What the code alone makes of it. A judge may replace it.
    var score: Double
    var due: Date?
    var nextCheck: Date
    var at: Date
    /// Nil lets the store tell a moved time from a changed condition.
    var change: AttentionMatter.Change?
    /// Ready to be told without a judge, as a meeting is. A reply waits as a candidate until it is judged.
    var opens: Bool
}

/// Finds matters in the rows an index gained since its cursor, and in a list of events. Pure SQL and heuristics: no model, nothing leaves the database.
/// Each pass reads at most `AttentionStore.scanLimit` rows past the cursor, so cost follows what is new, never the size of the inbox.
enum AttentionScan {
    struct Resolution: Equatable { var origin: PersonalOrigin; var ref: String; var upTo: Int64 }
    struct Found { var findings: [AttentionFinding] = []; var resolutions: [Resolution] = []; var cursor: Int64 }

    static let horizon: TimeInterval = 48 * 3_600
    /// A meeting is told this long before it starts.
    static let prepLead: TimeInterval = 600
    private static let messageWindow: TimeInterval = 3 * 86_400, mailWindow: TimeInterval = 7 * 86_400
    private static let conflictLimit = 20

    private static let request = NSRegularExpression.constant(#"(?i)\b(?:please|pls|let me know|lmk|can you|could you|would you|will you|are you|do you|any update|thoughts|when can|get back to me|need you|need your)\b"#)
    private static let urgent = NSRegularExpression.constant(#"(?i)\b(?:urgent|asap|today|tonight|tomorrow|deadline|important|eod)\b"#)
    private static let automated = NSRegularExpression.constant(#"(?i)(?:no[-._]?reply|do[-._]?not[-._]?reply|notifications?@|mailer-daemon|postmaster|bounce|newsletter|alerts?@|digest)"#)
    private static let groupChat = NSRegularExpression.constant(#"^chat\d+$"#)
    private static let replyPrefix = NSRegularExpression.constant(#"^\s*(?:re|fwd?|aw|wg)(?:\[\d+\])?\s*:\s*"#, options: .caseInsensitive)

    // MARK: Messages

    /// The chats with new rows whose last row is a question or request from one person, not yet answered, and the chats whose last row is the person's own, which answers any matter there.
    static func messages(_ db: Database, now: Date) throws -> Found? {
        let top = try Int64.fetchOne(db, sql: "SELECT coalesce(max(id), 0) FROM messages") ?? 0
        let known = try Int64.fetchOne(db, sql: "SELECT value FROM cursors WHERE key = 'attention:messages'").flatMap { $0 <= top ? $0 : nil }
        let after = try known ?? Int64.fetchOne(db, sql: "SELECT min(id) - 1 FROM messages WHERE ts >= ?", arguments: [SourceDatabase.seconds(now.addingTimeInterval(-messageWindow))]) ?? top
        guard after < top else { return known == nil ? Found(cursor: top) : nil }
        let chats = try Row.fetchAll(db, sql: "SELECT chat, max(id) AS last_id FROM messages WHERE id > ? AND chat != '' GROUP BY chat ORDER BY last_id LIMIT ?", arguments: [after, AttentionStore.scanLimit])
        var found = Found(cursor: chats.count == AttentionStore.scanLimit ? chats.last?["last_id"] ?? top : top)
        for chat in chats.compactMap({ $0["chat"] as String? }) {
            guard let last = try Row.fetchOne(db, sql: "SELECT id, ts, handle, from_me, text FROM messages WHERE chat = ? ORDER BY ts DESC, id DESC LIMIT 1", arguments: [chat]),
                  let (id, ts, handle, mine, text) = last.readable("message", { (try $0.decode(forColumn: "id") as Int64, try $0.decode(forColumn: "ts") as Int64, try $0.decode(forColumn: "handle") as String,
                                                                                try $0.decode(forColumn: "from_me") as Bool, try $0.decode(forColumn: "text") as String) }) else { continue }
            if mine { found.resolutions.append(Resolution(origin: .messages, ref: chat, upTo: ts)); continue }
            let sent = SourceDatabase.date(ts)
            guard isOneToOne(chat: chat, handle: handle), !isShortCode(handle), asksForReply(text), now.timeIntervalSince(sent) <= messageWindow else { continue }
            let person = Identifier.key(handle)
            found.findings.append(AttentionFinding(key: "reply:messages:" + chat, kind: .reply, origin: .messages, ref: chat, personKey: person, title: try name(of: person, db) ?? handle, summary: flat(text),
                                                   evidenceSig: String(id), score: score(text), due: nil, nextCheck: max(now, sent.addingTimeInterval(AttentionStore.grace)), at: sent, change: .newInbound, opens: false))
        }
        return found
    }

    /// Whether the words ask the person for something: a question mark or a request phrase. O(length).
    static func asksForReply(_ text: String) -> Bool { text.contains("?") || request.hasMatch(in: text) }

    /// A chat named by its other person's handle. A group is `chat` and digits, or a name, neither of which is a handle.
    static func isOneToOne(chat: String, handle: String) -> Bool {
        !handle.isEmpty && !groupChat.hasMatch(in: chat) && chat.caseInsensitiveCompare(handle) == .orderedSame
    }

    /// A number too short to be a person's, such as a bank's or a code's.
    static func isShortCode(_ handle: String) -> Bool { !handle.contains("@") && handle.filter(\.isNumber).count < 7 }

    private static func score(_ text: String) -> Double {
        min(AttentionStore.unjudgedCeiling, 0.5 + (text.contains("?") ? 0.1 : 0) + (urgent.hasMatch(in: text) ? 0.05 : 0))
    }

    // MARK: Mail

    /// Inbox mail from someone the person has written to in the same conversation (or about the same subject, for mail indexed without one), or has had mail from before, with nothing sent since. Sent mail in a conversation answers it.
    static func mail(_ db: Database, now: Date) throws -> Found? {
        let top = try Int64.fetchOne(db, sql: "SELECT coalesce(max(id), 0) FROM mail") ?? 0
        let known = try Int64.fetchOne(db, sql: "SELECT value FROM cursors WHERE key = 'attention:mail'").flatMap { $0 <= top ? $0 : nil }
        let after = try known ?? Int64.fetchOne(db, sql: "SELECT min(id) - 1 FROM mail WHERE ts >= ?", arguments: [SourceDatabase.seconds(now.addingTimeInterval(-mailWindow))]) ?? top
        guard after < top else { return known == nil ? Found(cursor: top) : nil }
        let rows = try Row.fetchAll(db, sql: "SELECT id, ts, sender, subject, mailbox, conversation_id FROM mail WHERE id > ? ORDER BY id LIMIT ?", arguments: [after, AttentionStore.scanLimit])
        var found = Found(cursor: rows.count == AttentionStore.scanLimit ? rows.last?["id"] ?? top : top)
        var latest: [String: AttentionFinding] = [:]
        for row in rows {
            guard let (id, ts, sender, subject, mailbox, conversation) = row.readable("mail", { (try $0.decode(forColumn: "id") as Int64, try $0.decode(forColumn: "ts") as Int64, try $0.decode(forColumn: "sender") as String,
                                                                                 try $0.decode(forColumn: "subject") as String, try $0.decode(forColumn: "mailbox") as String, try $0.decode(forColumn: "conversation_id") as Int64?) }) else { continue }
            let norm = normalized(subject), box = mailbox.lowercased(), ref = conversation.map { "\(conversationPrefix)\($0)" } ?? norm
            if box.hasPrefix("sent") { found.resolutions.append(Resolution(origin: .mail, ref: ref, upTo: ts)); continue }
            let received = SourceDatabase.date(ts)
            guard box == "inbox", !norm.isEmpty, !automated.hasMatch(in: sender), let person = Identifier.key(sender), now.timeIntervalSince(received) <= mailWindow else { continue }
            let sent = try lastSent(db, ref: ref)
            guard (sent ?? 0) < ts, try sent != nil || weight(of: person, db) > 1 else { continue }
            let key = "reply:mail:\(ref):\(person)"
            latest[key] = AttentionFinding(key: key, kind: .reply, origin: .mail, ref: ref, personKey: person, title: try name(of: person, db) ?? sender, summary: flat(subject), evidenceSig: String(id), score: 0.5,
                                           due: nil, nextCheck: max(now, received.addingTimeInterval(AttentionStore.grace)), at: received, change: .newInbound, opens: false)
        }
        found.findings = Array(latest.values)
        return found
    }

    /// The subject without its Re:, Fwd: and spacing, lowercase and at most 80 characters, so a reply and its original are one subject. O(length).
    static func normalized(_ subject: String) -> String {
        var text = PersonalGraph.fold(subject)
        while let match = replyPrefix.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let range = Range(match.range, in: text) { text.removeSubrange(range) }
        return String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
    }

    /// What a mail matter's `ref` starts with when it rests on a Mail conversation and not on a subject.
    static let conversationPrefix = "conv:"

    /// When the person last sent mail in the matter's conversation, or under its subject when it has no conversation. O(log n) for a conversation.
    static func lastSent(_ db: Database, ref: String) throws -> Int64? {
        guard ref.hasPrefix(conversationPrefix), let conversation = Int64(ref.dropFirst(conversationPrefix.count)) else { return try lastSent(db, subject: ref) }
        return try Int64.fetchOne(db, sql: "SELECT max(ts) FROM mail WHERE conversation_id = ? AND mailbox LIKE 'Sent%'", arguments: [conversation])
    }

    /// When the person last sent mail with this normalized subject, from the full-text index so a long Sent folder is not walked. O(log n + matches), at most 20 read.
    static func lastSent(_ db: Database, subject norm: String) throws -> Int64? {
        let words = norm.split { !$0.isLetter && !$0.isNumber }
        guard !words.isEmpty else { return nil }
        let rows = try Row.fetchAll(db, sql: "SELECT subject, ts FROM mail WHERE mailbox LIKE 'Sent%' AND id IN (SELECT rowid FROM mail_fts WHERE mail_fts MATCH ?) ORDER BY ts DESC LIMIT 20",
                                    arguments: ["subject : \"" + words.joined(separator: " ") + "\""])
        return rows.first { normalized($0["subject"] ?? "") == norm }?["ts"]
    }

    private static func weight(of person: String, _ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT e.count FROM entity_keys k JOIN entities e ON e.id = k.entity_id WHERE k.key = ?", arguments: [person]) ?? 0
    }

    // MARK: Calendar

    /// Prep for each event in the next two days that has people or a call link, and each pair of busy events that overlap. O(n log n) for n events.
    /// A recurring event's id already ends in the occurrence's start. A single event keeps its bare id, so moving it is a change to the matter and not a new one.
    static func calendar(_ events: [AttentionEvent], now: Date) -> [AttentionFinding] {
        let end = now.addingTimeInterval(horizon)
        let ahead = events.filter { !$0.allDay && $0.end > now && $0.start < end }.sorted { $0.start < $1.start }
        var found: [AttentionFinding] = []
        for event in ahead where event.start > now && event.busy && (!event.attendees.isEmpty || event.hasLink) {
            let people = event.attendees.joined(separator: ", ")
            found.append(AttentionFinding(key: "prep:cal:" + event.id, kind: .prep, origin: .calendar, ref: event.id, personKey: nil, title: event.title, summary: String(people.prefix(150)) + "\n" + flat(event.notes),
                                          evidenceSig: signature([String(Int64(event.start.timeIntervalSince1970)), event.title, event.attendees.sorted().joined(separator: ","), String(event.hasLink)]), score: 0.9,
                                          due: event.start, nextCheck: max(now, event.start.addingTimeInterval(-prepLead)), at: event.start, change: nil, opens: true))
        }
        var active: [AttentionEvent] = []
        var pairs = 0
        for event in ahead where event.busy {
            active.removeAll { $0.end <= event.start }
            for other in active where event.start > now && pairs < conflictLimit {
                pairs += 1
                let (a, b) = other.id < event.id ? (other, event) : (event, other)
                found.append(AttentionFinding(key: "conflict:cal:\(a.id)|\(b.id)", kind: .conflict, origin: .calendar, ref: a.id + "|" + b.id, personKey: nil, title: a.title, summary: b.title,
                                              evidenceSig: signature([a, b].flatMap { [String(Int64($0.start.timeIntervalSince1970)), String(Int64($0.end.timeIntervalSince1970))] }), score: 0.75,
                                              due: event.start, nextCheck: now, at: event.start, change: nil, opens: true))
            }
            active.append(event)
        }
        return found
    }

    // MARK: Shared

    /// A stable fingerprint of some strings: 64-bit FNV-1a in hex. It only has to differ when the evidence does.
    static func signature(_ parts: [String]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in parts.joined(separator: "\u{1F}").utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return String(hash, radix: 16)
    }

    private static func name(of person: String?, _ db: Database) throws -> String? {
        guard let person else { return nil }
        return try String.fetchOne(db, sql: "SELECT e.name FROM entity_keys k JOIN entities e ON e.id = k.entity_id WHERE k.key = ?", arguments: [person])
    }

    private static func flat(_ text: String) -> String { String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(AttentionMatter.summaryLimit)) }
}
