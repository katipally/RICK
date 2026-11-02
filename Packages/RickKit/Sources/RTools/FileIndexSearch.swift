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
    static let candidateCap = 500
    /// Rows a name-substring scan may add: the shortest names that start with the text, then the shortest that contain it.
    static let substringCap = 300
    /// The scan reads every row, so it runs only for a single word of at least `substringMinimum` letters, and only when the word index found fewer rows than `substringBelow`.
    static let substringBelow = 10
    static let substringMinimum = 3
    static let maxWords = 8

    /// Words in `text`, lowercased and without accents, split where a letter or digit ends.
    static func words(_ text: String, limit: Int = .max) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(limit).map(String.init)
    }

    /// Rows past this many names the vector side adds to the list it merges, per query.
    static let vectorCap = 100
    /// Reciprocal rank fusion with the usual k. A name match counts fully, a meaning-only match a quarter, so an exact name stays on top and a concept match follows the first name hits.
    static let fusionK = 60.0
    static let vectorWeight = 0.25
    /// How long a query waits for the meaning side. A cold model or matrix takes longer and keeps loading for the next query.
    static let semanticBudget = Duration.milliseconds(250)

    static func range(of scope: String?) -> [String]? {
        scope.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }.map { [$0 + "/", $0 + "0"] }
    }

    /// Best matches for `query` by name and by meaning, best first. `scope` limits results to a folder.
    /// The keyword list (`lexicalSearch`) and the vector list are merged by position before `limit` cuts, so a concept hit can enter a long list.
    /// Without vectors, or when the meaning side is not ready within `semanticBudget`, this is the keyword list alone.
    public nonisolated func search(_ query: String, under scope: String? = nil, limit: Int = 50) async -> [FileHit] {
        guard limit > 0 else { return [] }
        var leg: Task<[FileHit]?, Never>?
        if let semantic, status.vectors > 0 {
            let range = Self.range(of: scope)
            leg = Task { await semantic.nearest(query, under: range, limit: Self.vectorCap) }
        }
        let lexical = lexicalSearch(query, under: scope, limit: limit)
        guard let leg, let vector = await Self.within(Self.semanticBudget, leg).flatMap({ $0 }), !vector.isEmpty else { return lexical }
        return Self.fuse(lexical, vector, limit: limit)
    }

    static func within<T: Sendable>(_ budget: Duration, _ task: Task<T, Never>) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: budget); return nil }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// O(n + m log m) for n keyword and m vector hits.
    static func fuse(_ lexical: [FileHit], _ vector: [FileHit], limit: Int) -> [FileHit] {
        var scores: [String: Double] = [:], hits: [String: FileHit] = [:]
        for (rank, hit) in lexical.enumerated() { scores[hit.path, default: 0] += 1 / (fusionK + Double(rank + 1)); hits[hit.path] = hit }
        for (rank, hit) in vector.enumerated() { scores[hit.path, default: 0] += vectorWeight / (fusionK + Double(rank + 1)); hits[hit.path] = hits[hit.path] ?? hit }
        return hits.values.map { FileHit(path: $0.path, name: $0.name, isDirectory: $0.isDirectory, size: $0.size, modified: $0.modified, score: scores[$0.path] ?? 0) }
            .sorted { ($0.score, $1.path.utf8.count) > ($1.score, $0.path.utf8.count) }.prefix(limit).map { $0 }
    }

    /// Keyword matches for `query`, or nothing when nothing clears the bar. `scope` limits results to a folder.
    /// Reads at most `candidateCap` rows by bm25 (name weighted 3x, newest first among equals), then ranks them in O(c log c).
    /// Several words must all match first; only when that finds fewer than `limit` rows does a second read let any one word match. The word index costs O(matches) for a rare word and
    /// is bounded by the prefix index for a short one; the substring scan is O(N + m log s) for m name matches kept to the best s = `substringCap`, and only runs when a lone word found too few rows.
    /// The result is one plain list, best first, so another ranked list can be merged with it by position.
    /// A row clears the bar when it covers at least half the query words or sits two standard deviations above the other candidates.
    nonisolated func lexicalSearch(_ query: String, under scope: String? = nil, limit: Int = 50) -> [FileHit] {
        let words = Self.words(query, limit: Self.maxWords)
        guard !words.isEmpty, limit > 0 else { return [] }
        let range = Self.range(of: scope)
        let scopeSQL = range == nil ? "" : " AND e.path > ? AND e.path < ?"
        let terms = words.map { "\"\($0)\"*" }
        var candidates: [(row: Row, bm25: Double?)] = []
        do {
            try pool.read { db in
                func matches(_ match: String) throws -> [Row] {
                    try Row.fetchAll(db, sql: """
                        SELECT e.path, e.name, e.is_dir, e.size, e.mtime, bm25(entry_fts, 3.0, 1.0) AS score FROM entry_fts JOIN entry e ON e.id = entry_fts.rowid
                        WHERE entry_fts MATCH ?\(scopeSQL) ORDER BY score, e.mtime DESC LIMIT \(Self.candidateCap)
                        """, arguments: StatementArguments([match] + (range ?? [])))
                }
                var found = try matches(terms.joined(separator: " AND "))
                if found.count < limit, terms.count > 1 {
                    let have = Set(found.map { $0["path"] as String })
                    found += try matches(terms.joined(separator: " OR ")).filter { !have.contains($0["path"]) }
                }
                candidates = found.map { ($0, -($0["score"] as Double)) }
                guard found.count < Self.substringBelow, words.count == 1, words[0].count >= Self.substringMinimum else { return }
                let have = Set(found.map { $0["path"] as String })
                let pattern = "%" + words[0].replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_") + "%"
                let extra = try Row.fetchAll(db, sql: """
                    SELECT e.path, e.name, e.is_dir, e.size, e.mtime FROM entry e WHERE e.name LIKE ? ESCAPE '\\'\(scopeSQL)
                    ORDER BY e.name LIKE ? ESCAPE '\\' DESC, e.mtime DESC LIMIT \(Self.substringCap)
                    """, arguments: StatementArguments([pattern] + (range ?? []) + [String(pattern.dropFirst())]))
                candidates += extra.filter { !have.contains($0["path"]) }.map { ($0, nil) }
            }
        } catch {
            if isCorrupt(error) { Task { await rebuild() } }
            return []
        }
        return Self.rank(candidates, words: words, roots: roots, limit: limit)
    }

    /// Weights beyond the text match, each below one clear name match: an exact name, a name that starts with the query, shorter paths, a query that is most of the name, and recent edits.
    static func rank(_ candidates: [(row: Row, bm25: Double?)], words: [String], roots: [String], limit: Int, now: Date = Date()) -> [FileHit] {
        let scores = candidates.compactMap(\.bm25)
        let mean = scores.reduce(0, +) / Double(max(scores.count, 1))
        let spread = (scores.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(scores.count, 1))).squareRoot()
        let usesZ = scores.count >= 5 && spread > 0
        let queryLength = Double(words.reduce(0) { $0 + $1.count })
        func isCovered(_ word: String, by tokens: [String]) -> Bool { tokens.contains { $0.hasPrefix(word) || ($0.count >= 3 && word.hasPrefix($0)) } }
        let hits = candidates.compactMap { candidate -> FileHit? in
            let path: String = candidate.row["path"], name: String = candidate.row["name"], isDirectory: Bool = candidate.row["is_dir"]
            let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let nameWords = Self.words(name)
            var covered = words.filter { isCovered($0, by: nameWords) || folded.contains($0) }.count
            let relative = roots.first { path.hasPrefix($0 + "/") }.map { String(path.dropFirst($0.count + 1)) } ?? path
            if covered < words.count {
                let tokens = Self.words(relative)
                covered = words.filter { isCovered($0, by: tokens) || folded.contains($0) }.count
            }
            let coverage = Double(covered) / Double(words.count)
            let z = usesZ ? ((candidate.bm25 ?? mean) - mean) / spread : 0
            guard coverage >= 0.5 || z >= 2 else { return nil }
            let stem = isDirectory ? nameWords : Self.words((name as NSString).deletingPathExtension)
            let nameBonus = folded.hasPrefix(words[0]) ? 1.0 : (nameWords.contains { $0.hasPrefix(words[0]) } ? 0.5 : 0)
            let exact = stem == words ? 2.0 : 0
            let specificity = min(queryLength / Double(max(stem.reduce(0) { $0 + $1.count }, 1)), 1)
            let depth = Double(relative.utf8.count { $0 == UInt8(ascii: "/") })
            let modified = Date(timeIntervalSince1970: candidate.row["mtime"])
            let recency = 0.3 / (1 + max(now.timeIntervalSince(modified), 0) / (90 * 86_400))
            let score = z + 2.0 * pow(coverage, 1.5) + nameBonus + exact + 0.5 * specificity + recency - 0.1 * depth
            return FileHit(path: path, name: name, isDirectory: isDirectory, size: candidate.row["size"], modified: modified, score: score)
        }
        return Array(hits.sorted { ($0.score, $1.path.utf8.count) > ($1.score, $0.path.utf8.count) }.prefix(limit))
    }
}
