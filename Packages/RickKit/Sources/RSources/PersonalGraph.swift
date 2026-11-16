import Foundation
import GRDB
import RHome

/// Something a source saw: a person, place, topic or habit, under every identifier it is known by. Identifiers are normalized strings such as `tel:4155550123`,
/// `mail:a@b.com`, `geo:37.774,-122.419` or `name:alex smith`; two mentions that share one name the same entity.
struct Mention: Sendable, Equatable {
    var kind: PersonalKind
    var key: String
    var aliases: [String] = []
    var name: String
    /// Nil adds no origin, so naming an entity from Contacts never makes it readable by a route its sources do not allow.
    var origin: PersonalOrigin?
    var at: Date
    /// How many sightings this stands for, so a thousand messages from one handle cost one write.
    var weight = 1
}

/// People, places, topics and habits, with an edge between two that were seen together and a count and last-seen on both. Entities merge by identifier:
/// a phone number and an email that Contacts says belong to one person become one entity. Resolving a mention is one hash lookup per identifier inside a batch
/// and one B-tree probe the first time the batch meets it, so a batch of M mentions with k identifiers each costs O(M k log N) for N entities, and a merge costs
/// O(edges of the entity merged away). A name already held by its entity is not indexed again.
final class PersonalGraph: Sendable {
    /// Past this, the entities seen least are dropped at the next purge.
    static let entityLimit = 50_000
    /// Most entities of one co-occurrence group that are linked pairwise.
    static let groupLimit = 8
    static let placeholder = "Near "

    let database: SourceDatabase
    init(database: SourceDatabase) { self.database = database }

    // MARK: Writing

    /// Applies every group in one transaction. The mentions of a group were seen together, so each pair of their entities gets an edge.
    func record(_ groups: [[Mention]]) async throws {
        guard !groups.isEmpty else { return }
        try await database.writer.write { db in
            var cache: [String: Int64] = [:]
            for group in groups {
                var ids: [Int64] = []
                for mention in group {
                    let id = try Self.resolve(mention, db, &cache)
                    if !ids.contains(id) { ids.append(id) }
                }
                let at = SourceDatabase.seconds(group.map(\.at).max() ?? .now)
                for (i, a) in ids.prefix(Self.groupLimit).enumerated() {
                    for b in ids.prefix(Self.groupLimit).dropFirst(i + 1) {
                        try db.cachedStatement(sql: """
                            INSERT INTO edges (a, b, count, last_ts) VALUES (?, ?, 1, ?)
                            ON CONFLICT (a, b) DO UPDATE SET count = count + 1, last_ts = max(last_ts, excluded.last_ts)
                            """).execute(arguments: [min(a, b), max(a, b), at])
                    }
                }
            }
        }
    }

    /// Sets a habit's own count, since a habit is detected again every day and must not grow by being seen again.
    func setHabit(key: String, name: String, days: Int, origins: [PersonalOrigin], at: Date) async throws {
        try await database.writer.write { db in
            var cache: [String: Int64] = [:]
            let id = try Self.resolve(Mention(kind: .habit, key: key, name: name, origin: origins.first ?? .browser, at: at, weight: 0), db, &cache)
            try db.execute(sql: "UPDATE entities SET count = ?, name = ?, origins = origins | ?, last_ts = ? WHERE id = ?", arguments: [days, name, PersonalOrigin.mask(origins), SourceDatabase.seconds(at), id])
            try Self.index(names: name, of: id, db)
        }
    }

    private static func resolve(_ mention: Mention, _ db: Database, _ cache: inout [String: Int64]) throws -> Int64 {
        let keys = [mention.key] + mention.aliases
        var found: [Int64] = []
        for key in keys {
            guard let id = try cache[key] ?? Int64.fetchOne(db.cachedStatement(sql: "SELECT entity_id FROM entity_keys WHERE key = ?"), arguments: [key]) else { continue }
            cache[key] = id
            if !found.contains(id) { found.append(id) }
        }
        let at = SourceDatabase.seconds(mention.at)
        let id: Int64
        if let first = found.min() {
            id = first
            for other in found where other != first {
                try merge(other, into: first, db)
                for (key, value) in cache where value == other { cache[key] = first }
            }
            try db.cachedStatement(sql: """
                UPDATE entities SET count = count + ?, first_ts = min(first_ts, ?), last_ts = max(last_ts, ?), origins = origins | ? WHERE id = ?
                """).execute(arguments: [mention.weight, at, at, mention.origin?.bit ?? 0, id])
            let old = try String.fetchOne(db.cachedStatement(sql: "SELECT name FROM entities WHERE id = ?"), arguments: [id]) ?? ""
            if mention.name != old {
                if rank(mention.name, over: old) { try db.cachedStatement(sql: "UPDATE entities SET name = ? WHERE id = ?").execute(arguments: [mention.name, id]) }
                try index(names: mention.name, of: id, db)
            }
        } else {
            try db.cachedStatement(sql: "INSERT INTO entities (kind, name, count, first_ts, last_ts, origins) VALUES (?, ?, ?, ?, ?, ?)").execute(arguments: [mention.kind.rawValue, mention.name, mention.weight, at, at, mention.origin?.bit ?? 0])
            id = db.lastInsertedRowID
            try index(names: mention.name, of: id, db)
        }
        for key in keys where cache[key] != id {
            try db.cachedStatement(sql: "INSERT OR REPLACE INTO entity_keys (key, entity_id) VALUES (?, ?)").execute(arguments: [key, id])
            cache[key] = id
        }
        return id
    }

    /// Folds `other` into `first`: its keys, names, edges, count and origins move over and the row goes.
    private static func merge(_ other: Int64, into first: Int64, _ db: Database) throws {
        try db.execute(sql: "UPDATE entity_keys SET entity_id = ? WHERE entity_id = ?", arguments: [first, other])
        try db.execute(sql: "INSERT OR IGNORE INTO entity_names (name, entity_id) SELECT name, ? FROM entity_names WHERE entity_id = ?", arguments: [first, other])
        try db.execute(sql: """
            INSERT INTO edges (a, b, count, last_ts)
            SELECT min(?1, x), max(?1, x), count, last_ts FROM (SELECT b AS x, count, last_ts FROM edges WHERE a = ?2 UNION ALL SELECT a AS x, count, last_ts FROM edges WHERE b = ?2)
            WHERE x != ?1
            ON CONFLICT (a, b) DO UPDATE SET count = count + excluded.count, last_ts = max(last_ts, excluded.last_ts)
            """, arguments: [first, other])
        let names = try Row.fetchAll(db, sql: "SELECT id, name FROM entities WHERE id IN (?, ?)", arguments: [first, other]).reduce(into: [Int64: String]()) { $0[$1["id"]] = $1["name"] }
        try db.execute(sql: """
            UPDATE entities SET count = entities.count + o.count, first_ts = min(entities.first_ts, o.first_ts), last_ts = max(entities.last_ts, o.last_ts), origins = entities.origins | o.origins
            FROM (SELECT count, first_ts, last_ts, origins FROM entities WHERE id = ?2) AS o WHERE entities.id = ?1
            """, arguments: [first, other])
        if let theirs = names[other], rank(theirs, over: names[first] ?? "") { try db.execute(sql: "UPDATE entities SET name = ? WHERE id = ?", arguments: [theirs, first]) }
        try db.execute(sql: "DELETE FROM entities WHERE id = ?", arguments: [other])
    }

    /// A raw handle or a coordinate stands in until a real name turns up; among real names the one with more words wins.
    static func rank(_ new: String, over old: String) -> Bool {
        func weight(_ name: String) -> Int {
            if name.isEmpty || name.hasPrefix(placeholder) || name.contains("@") || name.first.map({ $0 == "+" || $0.isNumber }) == true { return 0 }
            return 1 + name.split(separator: " ").count
        }
        return weight(new) > weight(old)
    }

    /// Lowercased, accent-folded name and each of its words, so a person is found by "alex smith", "alex" or "smith".
    static func nameKeys(_ name: String) -> [String] {
        let folded = fold(name)
        guard rank(name, over: "") else { return [] }
        let words = folded.split(separator: " ").map(String.init).filter { $0.count > 1 }
        return Array(Set([folded] + words))
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func index(names name: String, of id: Int64, _ db: Database) throws {
        for key in nameKeys(name) { try db.cachedStatement(sql: "INSERT OR IGNORE INTO entity_names (name, entity_id) VALUES (?, ?)").execute(arguments: [key, id]) }
    }

    // MARK: Contacts

    /// People that Contacts has not been asked about, oldest first. O(limit) through the partial index.
    func unresolved(limit: Int) async throws -> [(id: Int64, name: String, key: String)] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name, (SELECT key FROM entity_keys WHERE entity_id = entities.id LIMIT 1) AS key FROM entities WHERE resolved = 0 AND kind = 'person' ORDER BY id LIMIT ?
                """, arguments: [limit]).compactMap { row -> (id: Int64, name: String, key: String)? in
                row.readable("person") { row in
                    guard let key: String = try row.decode(forColumn: "key") else { return nil }
                    return (try row.decode(forColumn: "id"), try row.decode(forColumn: "name"), key)
                }.flatMap { $0 }
            }
        }
    }

    func markResolved(_ ids: [Int64]) async throws {
        try await database.writer.write { db in
            for id in ids { try db.cachedStatement(sql: "UPDATE entities SET resolved = 1 WHERE id = ?").execute(arguments: [id]) }
        }
    }

    // MARK: Reading

    struct Entity: Sendable, Equatable {
        var id: Int64
        var kind: PersonalKind
        var name: String
        var count: Int
        var first: Date
        var last: Date
        var origins: Int
    }

    private static func entity(_ row: Row) throws -> Entity {
        Entity(id: try row.decode(forColumn: "id"), kind: PersonalKind(rawValue: try row.decode(forColumn: "kind")) ?? .topic, name: try row.decode(forColumn: "name"), count: try row.decode(forColumn: "count"),
               first: SourceDatabase.date(try row.decode(forColumn: "first_ts")), last: SourceDatabase.date(try row.decode(forColumn: "last_ts")), origins: try row.decode(forColumn: "origins"))
    }

    /// Entities of `kinds` whose name holds every word of `query`, seen inside `from...to`, most seen first. The first word picks candidates by prefix in `entity_names`,
    /// O(log N + matches); an empty query lists the most seen. Entities that no allowed origin taught Rick about are left out.
    func find(_ query: String, kinds: [PersonalKind], allowed: Int, from: Date?, to: Date?, limit: Int) async throws -> [Entity] {
        let words = Self.fold(query).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let kinds = kinds.map(\.rawValue)
        return try await database.writer.read { db in
            var sql = "SELECT * FROM entities WHERE kind IN (\(databaseQuestionMarks(count: kinds.count))) AND origins & ? != 0 AND last_ts >= ? AND first_ts <= ?"
            var arguments = StatementArguments(kinds)
            arguments += [allowed, from.map(SourceDatabase.seconds) ?? 0, to.map(SourceDatabase.seconds) ?? Int64.max]
            if let first = words.first {
                sql += " AND id IN (SELECT entity_id FROM entity_names WHERE name >= ? AND name < ?)"
                arguments += [first, first + "\u{10FFFF}"]
            }
            sql += " ORDER BY count DESC, last_ts DESC LIMIT ?"
            arguments += [words.count > 1 ? 200 : limit]
            let found = try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap { $0.readable("entity", Self.entity) }
            return Array(found.filter { entity in
                let name = Self.fold(entity.name)
                return words.dropFirst().allSatisfy { name.contains($0) }
            }.prefix(limit))
        }
    }

    /// The entities seen with `id` most often that an allowed origin knows. Two index probes, O(log E + degree).
    func neighbors(of id: Int64, allowed: Int, limit: Int) async throws -> [(entity: Entity, count: Int)] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT e.*, n.count AS seen FROM (SELECT b AS other, count FROM edges WHERE a = ?1 UNION ALL SELECT a AS other, count FROM edges WHERE b = ?1) n
                JOIN entities e ON e.id = n.other WHERE e.origins & ?2 != 0 ORDER BY n.count DESC LIMIT ?3
                """, arguments: [id, allowed, limit]).compactMap { row in row.readable("entity") { (try Self.entity($0), try $0.decode(forColumn: "seen")) } }
        }
    }

    /// Known people and places whose name appears in `words`. Every window of one to three words is looked up in `entity_names` in one query, O(W log N) for W words.
    /// A window counts only when one of its words starts with a capital letter, so a message with none costs no query, and a single word counts only when it names exactly
    /// one entity, so "Mark" the verb and two Alexes name nobody.
    func mentioned(in words: String, allowed: Int, limit: Int) async throws -> [Entity] {
        let tokens = words.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).prefix(80).map(String.init)
        let capital = { (word: String) in word.first?.isUppercase == true }
        guard tokens.contains(where: capital) else { return [] }
        var windows: [(text: String, capitalized: Bool)] = []
        for size in 1...3 {
            for start in tokens.indices where start + size <= tokens.count {
                let slice = tokens[start..<start + size]
                windows.append((Self.fold(slice.joined(separator: " ")), slice.contains(where: capital)))
            }
        }
        let wanted = Dictionary(windows.filter(\.capitalized).map { ($0.text, $0.text.contains(" ")) }, uniquingKeysWith: { $0 || $1 })
        guard !wanted.isEmpty else { return [] }
        return try await database.writer.read { db in
            var owners: [String: [Int64]] = [:]
            for chunk in Array(wanted.keys).chunked(200) {
                for row in try Row.fetchAll(db, sql: "SELECT name, entity_id FROM entity_names WHERE name IN (\(databaseQuestionMarks(count: chunk.count)))", arguments: StatementArguments(chunk)) {
                    if let name: String = try? row.decode(forColumn: "name"), let id: Int64 = try? row.decode(forColumn: "entity_id") { owners[name, default: []].append(id) }
                    else { RickLog.error("Skipped unreadable entity name") }
                }
            }
            let ids = Set(owners.compactMap { name, ids in wanted[name] == true || ids.count == 1 ? ids : nil }.joined())
            guard !ids.isEmpty else { return [] }
            let list = ids.sorted()
            return try Row.fetchAll(db, sql: "SELECT * FROM entities WHERE id IN (\(databaseQuestionMarks(count: list.count))) AND kind IN ('person', 'place') AND origins & ? != 0 ORDER BY count DESC LIMIT ?",
                                    arguments: StatementArguments(list) + [allowed, limit]).compactMap { $0.readable("entity", Self.entity) }
        }
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] { stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) } }
}
