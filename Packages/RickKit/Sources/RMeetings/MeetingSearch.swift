import Foundation
import GRDB
import RHome

extension MeetingStore: MeetingSearching {
    /// Most keyword-matched lines read before they are grouped by meeting.
    static let keywordLimit = 200
    /// Best lines shown per meeting.
    static let linesPerHit = 3

    /// Lines ranked by bm25 (all words first, any word when that finds nothing), grouped by meeting in rank order; then meetings whose title or summary contain the phrase.
    /// A query of one or two characters matches words that start with it, newest meetings first; an empty query lists the newest meetings.
    /// O(matches), bounded by `keywordLimit`, plus O(M) for the title scan over meetings in range.
    public func search(_ query: String, from: Date?, to: Date?, limit: Int) async throws -> [MeetingHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(limit, 1), 20)
        let (clause, scope) = Self.scope(from: from, to: to)
        return try await database.writer.read { [self] db in
            if query.isEmpty {
                return try hits(db, ids: String.fetchAll(db, sql: "SELECT m.id FROM meetings m WHERE 1 = 1\(clause) ORDER BY m.started_at DESC LIMIT ?", arguments: scope + [limit]), lines: [:])
            }
            var order: [String] = [], best: [String: [MeetingLine]] = [:]
            let escaped = query.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_")
            let short = query.count < 3
            let likes = short ? [escaped + "%", "% " + escaped + "%"] : ["%" + escaped + "%"]
            if short {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT l.meeting_id, l.channel, l.start_ms, l.end_ms, l.text
                    FROM lines l JOIN meetings m ON m.id = l.meeting_id
                    WHERE (l.text LIKE ? ESCAPE '\\' OR l.text LIKE ? ESCAPE '\\')\(clause) ORDER BY m.started_at DESC, l.start_ms LIMIT ?
                    """, arguments: StatementArguments(likes) + scope + [Self.keywordLimit])
                Self.collect(rows, order: &order, best: &best)
            }
            for pattern in short ? [] : [FTS5Pattern(matchingAllTokensIn: query), FTS5Pattern(matchingAnyTokenIn: query)].compactMap({ $0 }) {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT l.meeting_id, l.channel, l.start_ms, l.end_ms, l.text
                    FROM lines_fts JOIN lines l ON l.id = lines_fts.rowid JOIN meetings m ON m.id = l.meeting_id
                    WHERE lines_fts MATCH ?\(clause) ORDER BY bm25(lines_fts) LIMIT ?
                    """, arguments: [pattern] + scope + [Self.keywordLimit])
                Self.collect(rows, order: &order, best: &best)
                if !order.isEmpty { break }
            }
            if order.count < limit {
                let match = likes.map { _ in "m.title LIKE ? ESCAPE '\\' OR m.summary LIKE ? ESCAPE '\\'" }.joined(separator: " OR ")
                let titled = try String.fetchAll(db, sql: """
                    SELECT m.id FROM meetings m WHERE (\(match))\(clause) ORDER BY m.started_at DESC LIMIT ?
                    """, arguments: StatementArguments(likes.flatMap { [$0, $0] }) + scope + [limit])
                for id in titled where best[id] == nil { order.append(id) }
            }
            return try hits(db, ids: Array(order.prefix(limit)), lines: best.mapValues { $0.sorted { $0.startMS < $1.startMS } })
        }
    }

    public func meeting(id: String) async throws -> MeetingDetail? {
        try await database.writer.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id = ?", arguments: [id]) else { return nil }
            let ended: Int64? = try row.decode(forColumn: "ended_at")
            return MeetingDetail(id: id, title: try row.decode(forColumn: "title"), started: Self.date(try row.decode(forColumn: "started_at")), ended: ended.map(Self.date), state: MeetingState(rawValue: try row.decode(forColumn: "state")) ?? .failed,
                                 summary: try row.decode(forColumn: "summary"), note: try row.decode(forColumn: "note"), lines: try Self.lines(db, meeting: id), actionItems: try Self.actionItems(db, meeting: id))
        }
    }

    private static func collect(_ rows: [Row], order: inout [String], best: inout [String: [MeetingLine]]) {
        for row in rows {
            guard let line = Self.line(row) else { continue }
            guard let id = row["meeting_id"] as String? else { continue }
            if best[id] == nil { order.append(id) }
            if best[id, default: []].count < Self.linesPerHit { best[id, default: []].append(line) }
        }
    }

    private func hits(_ db: Database, ids: [String], lines: [String: [MeetingLine]]) throws -> [MeetingHit] {
        try ids.compactMap { id in
            guard let row = try Row.fetchOne(db, sql: "SELECT title, started_at, ended_at, summary FROM meetings WHERE id = ?", arguments: [id]) else { return nil }
            return row.readable("meeting") { row in
                let ended: Int64? = try row.decode(forColumn: "ended_at")
                return MeetingHit(id: id, title: try row.decode(forColumn: "title"), started: Self.date(try row.decode(forColumn: "started_at")), ended: ended.map(Self.date), summary: try row.decode(forColumn: "summary"), lines: lines[id] ?? [])
            }
        }
    }

    /// A meeting is in range when its span overlaps `from...to`; one still recording has no end yet and overlaps everything after its start.
    private static func scope(from: Date?, to: Date?) -> (String, StatementArguments) {
        var sql = "", arguments = StatementArguments()
        if let from { sql += " AND COALESCE(m.ended_at, \(Int64.max)) >= ?"; arguments += [millis(from)] }
        if let to { sql += " AND m.started_at <= ?"; arguments += [millis(to)] }
        return (sql, arguments)
    }
}

extension MeetingStore: MeetingManaging {
    public func setActionItem(id: Int64, status: MeetingActionItem.Status) async throws { try await setActionItem(id: id, status: status, reminderID: nil) }
}
