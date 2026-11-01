import Foundation
import GRDB

public struct FileHit: Sendable, Equatable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modified: Date
    public let score: Double
}

extension FileIndex {
    /// Candidates read from the index per query, before ranking.
    static let candidateCap = 400
    /// Rows a name-substring scan may add when the word index found fewer than `limit`.
    static let substringCap = 200
    static let maxWords = 8

    /// Words in `text`, lowercased and without accents, split where a letter or digit ends.
    static func words(_ text: String, limit: Int = .max) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(limit).map(String.init)
    }

    /// Best matches for `query`, or nothing when nothing clears the bar. `scope` limits results to a folder.
    /// Reads at most `candidateCap` rows by bm25 (name weighted 3x), then ranks them in O(c log c). The word index costs O(matches) for a rare word and
    /// is bounded by the prefix index for a short one; the substring scan is O(N) and only runs when the words found too few rows.
    /// A row clears the bar when it covers at least half the query words or sits two standard deviations above the other candidates.
    public nonisolated func search(_ query: String, under scope: String? = nil, limit: Int = 50) -> [FileHit] {
        let words = Self.words(query, limit: Self.maxWords)
        guard !words.isEmpty, limit > 0 else { return [] }
        let range = scope.map { ($0.hasSuffix("/") ? String($0.dropLast()) : $0) }.map { [$0 + "/", $0 + "0"] }
        let scopeSQL = range == nil ? "" : " AND e.path > ? AND e.path < ?"
        let match = words.map { "\"\($0)\"*" }.joined(separator: " OR ")
        var candidates: [(row: Row, bm25: Double?)] = []
        do {
            try pool.read { db in
                let found = try Row.fetchAll(db, sql: """
                    SELECT e.path, e.name, e.is_dir, e.size, e.mtime, bm25(entry_fts, 3.0, 1.0) AS score FROM entry_fts JOIN entry e ON e.id = entry_fts.rowid
                    WHERE entry_fts MATCH ?\(scopeSQL) ORDER BY score LIMIT \(Self.candidateCap)
                    """, arguments: StatementArguments([match] + (range ?? [])))
                candidates = found.map { ($0, -($0["score"] as Double)) }
                guard found.count < limit, words.count == 1 else { return }
                let have = Set(found.map { $0["path"] as String })
                let pattern = "%" + words[0].replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_") + "%"
                let extra = try Row.fetchAll(db, sql: """
                    SELECT e.path, e.name, e.is_dir, e.size, e.mtime FROM entry e WHERE e.name LIKE ? ESCAPE '\\'\(scopeSQL) LIMIT \(Self.substringCap)
                    """, arguments: StatementArguments([pattern] + (range ?? [])))
                candidates += extra.filter { !have.contains($0["path"]) }.map { ($0, nil) }
            }
        } catch {
            if isCorrupt(error) { Task { await rebuild() } }
            return []
        }
        return Self.rank(candidates, words: words, roots: roots, limit: limit)
    }

    static func rank(_ candidates: [(row: Row, bm25: Double?)], words: [String], roots: [String], limit: Int) -> [FileHit] {
        let scores = candidates.compactMap(\.bm25)
        let mean = scores.reduce(0, +) / Double(max(scores.count, 1))
        let spread = (scores.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(scores.count, 1))).squareRoot()
        let usesZ = scores.count >= 5 && spread > 0
        let hits = candidates.compactMap { candidate -> FileHit? in
            let path: String = candidate.row["path"], name: String = candidate.row["name"]
            let relative = roots.first { path.hasPrefix($0 + "/") }.map { String(path.dropFirst($0.count + 1)) } ?? path
            let tokens = Self.words(relative)
            let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let covered = words.filter { word in tokens.contains { $0.hasPrefix(word) || ($0.count >= 3 && word.hasPrefix($0)) } || folded.contains(word) }.count
            let coverage = Double(covered) / Double(words.count)
            let z = usesZ ? ((candidate.bm25 ?? mean) - mean) / spread : 0
            guard coverage >= 0.5 || z >= 2 else { return nil }
            let nameBonus = folded.hasPrefix(words[0]) ? 1.0 : (Self.words(name).contains { $0.hasPrefix(words[0]) } ? 0.5 : 0)
            let depth = Double(relative.utf8.count { $0 == UInt8(ascii: "/") })
            let score = z + 2.0 * pow(coverage, 1.5) + nameBonus - 0.05 * depth
            return FileHit(path: path, name: name, isDirectory: candidate.row["is_dir"], size: candidate.row["size"],
                           modified: Date(timeIntervalSince1970: candidate.row["mtime"]), score: score)
        }
        return Array(hits.sorted { ($0.score, $1.path.utf8.count) > ($1.score, $0.path.utf8.count) }.prefix(limit))
    }
}
