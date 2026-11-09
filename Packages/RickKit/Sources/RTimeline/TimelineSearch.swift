import Accelerate
import Foundation
import GRDB
import RHome

extension TimelineStore: TimelineSearching {
    /// Most keyword matches read before they are grouped by segment.
    static let keywordLimit = 200
    /// Digest hours and segments per hour a summary match adds to the ranking.
    static let digestHours = 5
    static let digestSegments = 3

    public func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int) async throws -> TimelineSearchResult {
        try await search(query, from: from, to: to, app: app, limit: limit, offset: 0)
    }

    /// Ranking reads at most `keywordLimit` keyword matches, so a page past what they and the meaning order hold comes back empty.
    public func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int, offset: Int) async throws -> TimelineSearchResult {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(limit, 1), 50), offset = max(offset, 0)
        let scope = Scope(from: from.map(Self.millis), to: to.map(Self.millis), app: app?.trimmingCharacters(in: .whitespaces).nilIfEmpty)
        if query.count < 3 {
            return try await database.writer.read { db in TimelineSearchResult(hits: try Self.recent(db, scope: scope, limit: limit, offset: offset), keywordOnly: false) }
        }
        let revision = embedder?.revision
        let vector: [Float]?
        if let embedder { vector = try await TimelineDatabase.offCooperativePool { embedder.unitVector(for: query) } } else { vector = nil }
        return try await database.writer.read { db in
            let keyword = try Self.keywordMatches(db, query: query, scope: scope)
            var meaning: [Int64] = []
            if let vector, let revision { meaning = try Self.meaningOrder(db, vector: vector, revision: revision, scope: scope) }
            let matches = Dictionary(uniqueKeysWithValues: keyword.map { ($0.segment, $0) })
            let summary = try Self.digestOrder(db, query: query, scope: scope)
            let caption = try Self.captionOrder(db, query: query, scope: scope)
            let hits = try Self.fuse(keyword: keyword.map(\.segment), meaning: meaning, summary: summary, caption: caption).dropFirst(offset).prefix(limit).compactMap { segment in
                try Self.hit(db, segment: segment, match: matches[segment])
            }
            return TimelineSearchResult(hits: hits, keywordOnly: vector == nil)
        }
    }

    /// A compaction that commits between the row read and the file check moves the picture from the still to a chunk, so a first miss reads the row again.
    public func frame(id: Int64) async throws -> TimelineFrame? {
        let first = try await load(frame: id)
        guard first?.image == .missing else { return first }
        return try await load(frame: id)
    }

    private func load(frame id: Int64) async throws -> TimelineFrame? {
        try await database.writer.read { [self] db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT f.*, s.bundle_id, s.app_name, s.window_title, s.url, c.path AS chunk_path
                FROM frames f JOIN segments s ON s.id = f.segment_id LEFT JOIN chunks c ON c.id = f.chunk_id WHERE f.id = ?
                """, arguments: [id]) else { return nil }
            let ts: Int64 = row["ts"]
            let text: String? = try (row["text"] as String?) ?? String.fetchOne(db, sql: "SELECT text FROM frames WHERE segment_id = ? AND ts <= ? AND text IS NOT NULL ORDER BY ts DESC LIMIT 1", arguments: [row["segment_id"] as Int64, ts])
            let exists = { (path: String?) in path.flatMap(self.file).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } }
            let image: TimelineImage
            if let still = exists(row["still"]) {
                image = .still(still)
            } else if let chunk = exists(row["chunk_path"]), let pts: Int = row["pts_ms"] {
                image = .chunk(chunk, presentationMS: pts)
            } else {
                image = .missing
            }
            return TimelineFrame(id: id, segmentID: row["segment_id"], time: Self.date(ts), bundleID: row["bundle_id"], app: row["app_name"], windowTitle: row["window_title"], url: row["url"],
                                 text: text, width: row["width"], height: row["height"], image: image)
        }
    }

    // MARK: Ranking

    /// Reciprocal rank fusion of a word order, a meaning order, a digest order and a caption order of segment ids, with `MemoryStore`'s offset. A tie goes to the newer segment. O(n log n).
    static func fuse(keyword: [Int64], meaning: [Int64], summary: [Int64] = [], caption: [Int64] = []) -> [Int64] {
        var weight: [Int64: Double] = [:]
        for order in [keyword, meaning, summary, caption] {
            for (rank, id) in order.enumerated() { weight[id, default: 0] += 1 / (MemoryStore.fusionOffset + Double(rank + 1)) }
        }
        return weight.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.map(\.key)
    }

    /// Segments of the best-ranked frames, one entry per segment in bm25 order, each with its best frame and snippet. All words first, any word when that finds nothing.
    /// O(matches), bounded by `keywordLimit`.
    private static func keywordMatches(_ db: Database, query: String, scope: Scope) throws -> [KeywordMatch] {
        for pattern in [FTS5Pattern(matchingAllTokensIn: query), FTS5Pattern(matchingAnyTokenIn: query)].compactMap({ $0 }) {
            var (clause, arguments) = scope.frameClause()
            arguments = [pattern] + arguments
            var seen = Set<Int64>()
            let rows = try Row.fetchAll(db, sql: """
                SELECT f.id AS frame, f.segment_id AS segment, snippet(frames_fts, 0, char(1), char(2), '…', 16) AS snippet
                FROM frames_fts JOIN frames f ON f.id = frames_fts.rowid JOIN segments s ON s.id = f.segment_id
                WHERE frames_fts MATCH ?\(clause) ORDER BY bm25(frames_fts) LIMIT ?
                """, arguments: arguments + [keywordLimit])
            let matches = rows.compactMap { row -> KeywordMatch? in
                let segment: Int64 = row["segment"]
                return seen.insert(segment).inserted ? KeywordMatch(segment: segment, frame: row["frame"], snippet: row["snippet"]) : nil
            }
            if !matches.isEmpty { return matches }
        }
        return []
    }

    /// Segments whose caption matches `query`, best first. All words first, any word when that finds nothing. O(matches), bounded by `keywordLimit`, through `segments_fts`.
    private static func captionOrder(_ db: Database, query: String, scope: Scope) throws -> [Int64] {
        let (clause, arguments) = scope.segmentClause()
        for pattern in [FTS5Pattern(matchingAllTokensIn: query), FTS5Pattern(matchingAnyTokenIn: query)].compactMap({ $0 }) {
            let ids = try Int64.fetchAll(db, sql: """
                SELECT s.id FROM segments_fts JOIN segments s ON s.id = segments_fts.rowid
                WHERE segments_fts MATCH ? AND s.kind = 'normal'\(clause) ORDER BY bm25(segments_fts) LIMIT ?
                """, arguments: StatementArguments([pattern]) + arguments + [keywordLimit])
            if !ids.isEmpty { return ids }
        }
        return []
    }

    /// Segments of the hours whose digest summary matches `query`, best digest first and the longest segments first within an hour. All words first, any word when
    /// that finds nothing. O(digestHours * (log S + segments in the hour)) through `digests_fts` and `segments_time`.
    private static func digestOrder(_ db: Database, query: String, scope: Scope) throws -> [Int64] {
        var (hours, arguments) = ("", StatementArguments())
        if let from = scope.from { hours += " AND d.end_ts >= ?"; arguments += [from] }
        if let to = scope.to { hours += " AND d.start_ts <= ?"; arguments += [to] }
        let (clause, segmentArguments) = scope.segmentClause()
        for pattern in [FTS5Pattern(matchingAllTokensIn: query), FTS5Pattern(matchingAnyTokenIn: query)].compactMap({ $0 }) {
            let windows = try Row.fetchAll(db, sql: """
                SELECT d.start_ts, d.end_ts FROM digests_fts JOIN digests d ON d.id = digests_fts.rowid
                WHERE digests_fts MATCH ?\(hours) ORDER BY bm25(digests_fts) LIMIT ?
                """, arguments: StatementArguments([pattern]) + arguments + [digestHours])
            guard !windows.isEmpty else { continue }
            return try windows.flatMap { window in
                try Int64.fetchAll(db, sql: """
                    SELECT s.id FROM segments s WHERE s.kind = 'normal' AND (s.digest <> '' OR s.caption <> '') AND s.start_ts >= ? AND s.start_ts < ?\(clause)
                    ORDER BY s.end_ts - s.start_ts DESC, s.id LIMIT ?
                    """, arguments: StatementArguments([window["start_ts"] as Int64, window["end_ts"] as Int64]) + segmentArguments + [digestSegments])
            }
        }
        return []
    }

    /// Segment ids by cosine to `vector`, best first, only those at `MemoryStore.minimumSimilarity` or above and stored by the same model revision.
    /// One pass over S' vectors of size d with a reused buffer: O(S' * d) and no allocation per row; vectors of another size are skipped.
    private static func meaningOrder(_ db: Database, vector: [Float], revision: String, scope: Scope) throws -> [Int64] {
        let (clause, arguments) = scope.segmentClause()
        var scratch = [Float](repeating: 0, count: vector.count)
        var scored: [(id: Int64, score: Float)] = []
        let rows = try Row.fetchCursor(db, sql: """
            SELECT v.segment_id, v.dim, v.vector FROM segment_vectors v JOIN segments s ON s.id = v.segment_id
            WHERE v.revision = ? AND s.kind = 'normal'\(clause)
            """, arguments: [revision] + arguments)
        while let row = try rows.next() {
            guard (row["dim"] as Int) == vector.count else { continue }
            let score = try row.withUnsafeData(named: "vector") { data -> Float? in
                guard let data, data.count == vector.count * MemoryLayout<Float>.size else { return nil }
                data.withUnsafeBytes { source in scratch.withUnsafeMutableBytes { $0.copyMemory(from: source) } }
                return vDSP.dot(scratch, vector)
            }
            if let score, Double(score) >= MemoryStore.minimumSimilarity { scored.append((row["segment_id"], score)) }
        }
        return scored.sorted { ($0.score, $0.id) > ($1.score, $1.id) }.map(\.id)
    }

    /// The newest normal segments, for a query too short to rank.
    private static func recent(_ db: Database, scope: Scope, limit: Int, offset: Int) throws -> [TimelineHit] {
        let (clause, arguments) = scope.segmentClause()
        let ids = try Int64.fetchAll(db, sql: "SELECT s.id FROM segments s WHERE s.kind = 'normal'\(clause) ORDER BY s.start_ts DESC LIMIT ? OFFSET ?", arguments: arguments + [limit, offset])
        return try ids.compactMap { try hit(db, segment: $0, match: nil) }
    }

    /// The hit for a segment: the matched frame, else the one nearest the middle of the span. Nil when the segment has no frames left.
    private static func hit(_ db: Database, segment id: Int64, match: KeywordMatch?) throws -> TimelineHit? {
        guard let segment = try Row.fetchOne(db, sql: "SELECT * FROM segments WHERE id = ?", arguments: [id]) else { return nil }
        let middle = ((segment["start_ts"] as Int64) + (segment["end_ts"] as Int64)) / 2
        let found = if let match {
            try Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE id = ?", arguments: [match.frame])
        } else {
            try Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE segment_id = ? AND ts >= ? ORDER BY ts LIMIT 1", arguments: [id, middle])
                ?? Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE segment_id = ? ORDER BY ts DESC LIMIT 1", arguments: [id])
        }
        guard let frame = found else { return nil }
        let caption: String? = segment["caption"]
        let snippet = match?.snippet ?? String((caption.flatMap { $0.isEmpty ? nil : $0 } ?? segment["digest"] as String).prefix(200)).replacing("\n", with: " ")
        return TimelineHit(frameID: frame["id"], segmentID: id, time: date(frame["ts"]), bundleID: segment["bundle_id"], app: segment["app_name"], windowTitle: segment["window_title"], url: segment["url"], snippet: snippet)
    }

    private struct KeywordMatch {
        let segment: Int64
        let frame: Int64
        let snippet: String
    }

    /// Time range and app filters. A frame is in range at its own time; a segment is in range when its span overlaps.
    private struct Scope {
        let from: Int64?
        let to: Int64?
        let app: String?

        func frameClause() -> (String, StatementArguments) { clause(from: "f.ts >= ?", to: "f.ts <= ?") }
        func segmentClause() -> (String, StatementArguments) { clause(from: "s.end_ts >= ?", to: "s.start_ts <= ?") }

        private func clause(from fromSQL: String, to toSQL: String) -> (String, StatementArguments) {
            var sql = "", arguments = StatementArguments()
            if let from { sql += " AND " + fromSQL; arguments += [from] }
            if let to { sql += " AND " + toSQL; arguments += [to] }
            if let app { sql += " AND (s.bundle_id = ? OR s.app_name = ? COLLATE NOCASE)"; arguments += [app, app] }
            return (sql, arguments)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
