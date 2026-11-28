import CryptoKit
import Foundation
import GRDB

public struct BookmarkItem: Sendable, Equatable {
    public var url: String, title: String, folder: String, source: String
    public var addedAt: Date?
    public init(url: String, title: String, folder: String, source: String, addedAt: Date? = nil) { self.url = url; self.title = title; self.folder = folder; self.source = source; self.addedAt = addedAt }
}

public struct HistoryItem: Sendable, Equatable {
    public var url: String, title: String, source: String
    public var visits: Int
    public var lastVisit: Date
    public init(url: String, title: String, visits: Int, lastVisit: Date, source: String) { self.url = url; self.title = title; self.visits = visits; self.lastVisit = lastVisit; self.source = source }
}

/// One domain's cookies as the browser layer encoded them. The store never reads the blob.
public struct CookieSetItem: Sendable, Equatable {
    public var domain: String, source: String
    public var cookies: Data
    public var count: Int
    public init(domain: String, cookies: Data, count: Int, source: String) { self.domain = domain; self.cookies = cookies; self.count = count; self.source = source }
}

public struct BrowserDataCounts: Sendable, Equatable {
    public var bookmarks = 0, history = 0, cookieDomains = 0, cookies = 0
    public var isEmpty: Bool { bookmarks == 0 && history == 0 && cookieDomains == 0 }
    public init() {}
}

/// Bookmarks, history and cookie sets imported from another browser. Credentials are never here: they live only in the Keychain (`BrowserVault`).
/// Bookmarks and cookie sets always sync; a history entry syncs only when its `sync` flag is set, which the newest `syncLimit` of each import get, so an import of years of history does not queue every visit.
public struct BrowserDataStore: Sendable {
    public static let syncLimit = 1000
    private let database: RickDatabase

    public init(database: RickDatabase) { self.database = database }

    /// A stable name for what the row is about, so the same page imported twice is one row and one CloudKit record.
    public static func id(_ parts: String...) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func install(in db: Database) throws {
        for sql in tables { try db.execute(sql: sql) }
    }

    private static let tables = [
        "CREATE TABLE browser_bookmark (id TEXT PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL, folder TEXT NOT NULL, added_at REAL, source TEXT NOT NULL, updated_at REAL NOT NULL)",
        "CREATE TABLE browser_history (id TEXT PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL, visits INTEGER NOT NULL, last_visit REAL NOT NULL, source TEXT NOT NULL, sync INTEGER NOT NULL DEFAULT 0)",
        "CREATE INDEX browser_history_recent ON browser_history (last_visit)",
        "CREATE TABLE browser_cookie_set (id TEXT PRIMARY KEY, domain TEXT NOT NULL UNIQUE, cookies BLOB NOT NULL, count INTEGER NOT NULL, updated_at REAL NOT NULL, source TEXT NOT NULL)",
        trigger("sync_bookmark_ins", "INSERT", "browser_bookmark", "Bookmark", "'bm-' || NEW.id"),
        trigger("sync_bookmark_upd", "UPDATE", "browser_bookmark", "Bookmark", "'bm-' || NEW.id"),
        trigger("sync_bookmark_del", "DELETE", "browser_bookmark", "Bookmark", "'bm-' || OLD.id", op: "delete"),
        trigger("sync_history_ins", "INSERT", "browser_history", "HistoryEntry", "'hist-' || NEW.id", also: "NEW.sync = 1"),
        trigger("sync_history_upd", "UPDATE", "browser_history", "HistoryEntry", "'hist-' || NEW.id", also: "NEW.sync = 1"),
        trigger("sync_history_del", "DELETE", "browser_history", "HistoryEntry", "'hist-' || OLD.id", also: "OLD.sync = 1", op: "delete"),
        trigger("sync_cookie_set_ins", "INSERT", "browser_cookie_set", "CookieSet", "'cks-' || NEW.id"),
        trigger("sync_cookie_set_upd", "UPDATE", "browser_cookie_set", "CookieSet", "'cks-' || NEW.id"),
        trigger("sync_cookie_set_del", "DELETE", "browser_cookie_set", "CookieSet", "'cks-' || OLD.id", op: "delete"),
    ]

    /// Silent while a transaction applies what came from iCloud, like every other sync trigger.
    private static func trigger(_ name: String, _ event: String, _ table: String, _ type: String, _ record: String, also: String? = nil, op: String = "save") -> String {
        """
        CREATE TRIGGER \(name) AFTER \(event) ON \(table) WHEN (SELECT applying FROM sync_flag) = 0\(also.map { " AND " + $0 } ?? "") BEGIN
        INSERT OR REPLACE INTO sync_outbox (record_type, record_name, op, queued_at) VALUES ('\(type)', \(record), '\(op)', CURRENT_TIMESTAMP); END
        """
    }

    /// O(n) upserts in one transaction. A repeat changes nothing, so it queues nothing.
    public func addBookmarks(_ items: [BookmarkItem]) async throws {
        try await database.writer.mappedWrite { db in
            let now = Date.now.timeIntervalSince1970
            for item in items {
                try db.execute(sql: """
                    INSERT INTO browser_bookmark (id, url, title, folder, added_at, source, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at WHERE browser_bookmark.title IS NOT excluded.title
                    """, arguments: [Self.id(item.folder, item.url), item.url, item.title, item.folder, item.addedAt?.timeIntervalSince1970, item.source, now])
            }
        }
    }

    /// Visits and the last visit only grow. `items` newest first: the first `syncLimit` are marked to sync.
    public func addHistory(_ items: [HistoryItem]) async throws {
        try await database.writer.mappedWrite { db in
            for (index, item) in items.enumerated() {
                try db.execute(sql: """
                    INSERT INTO browser_history (id, url, title, visits, last_visit, source, sync) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET visits = max(visits, excluded.visits), last_visit = max(last_visit, excluded.last_visit),
                        title = CASE WHEN excluded.title <> '' THEN excluded.title ELSE title END, sync = max(sync, excluded.sync)
                    WHERE excluded.last_visit > browser_history.last_visit OR excluded.visits > browser_history.visits OR excluded.sync > browser_history.sync
                    """, arguments: [Self.id(item.url), item.url, item.title, item.visits, item.lastVisit.timeIntervalSince1970, item.source, index < Self.syncLimit ? 1 : 0])
            }
        }
    }

    /// A domain's set is replaced whole: the later import wins.
    public func setCookieSets(_ sets: [CookieSetItem]) async throws {
        try await database.writer.mappedWrite { db in
            let now = Date.now.timeIntervalSince1970
            for set in sets {
                try db.execute(sql: """
                    INSERT INTO browser_cookie_set (id, domain, cookies, count, updated_at, source) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET cookies = excluded.cookies, count = excluded.count, updated_at = excluded.updated_at, source = excluded.source
                    """, arguments: [Self.id(set.domain), set.domain, set.cookies, set.count, now, set.source])
            }
        }
    }

    /// Bookmarks whose title, address or folder contain every word of `query`. A substring match cannot use an index, so this scans the table: O(n) in bookmarks, stopping at `limit`.
    public func searchBookmarks(_ query: String, limit: Int) async throws -> [BookmarkItem] {
        let (clause, arguments) = Self.containing(query, columns: ["title", "url", "folder"])
        return try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT url, title, folder, source FROM browser_bookmark\(clause) ORDER BY title COLLATE NOCASE LIMIT ?", arguments: arguments + [limit])
                .map { BookmarkItem(url: $0["url"], title: $0["title"], folder: $0["folder"], source: $0["source"]) }
        }
    }

    /// History entries whose title or address contain every word of `query`, newest first. Walks `browser_history_recent` from the newest and stops at `limit` matches: O(n) in the worst case, few rows when the words are common.
    public func searchHistory(_ query: String, limit: Int) async throws -> [HistoryItem] {
        let (clause, arguments) = Self.containing(query, columns: ["title", "url"])
        return try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT url, title, visits, last_visit, source FROM browser_history\(clause) ORDER BY last_visit DESC LIMIT ?", arguments: arguments + [limit])
                .map { HistoryItem(url: $0["url"], title: $0["title"], visits: $0["visits"], lastVisit: Date(timeIntervalSince1970: $0["last_visit"]), source: $0["source"]) }
        }
    }

    /// A WHERE clause (with its leading space) that needs each word of `query` in one of `columns`, case-insensitively. Empty for a blank query.
    private static func containing(_ query: String, columns: [String]) -> (clause: String, arguments: StatementArguments) {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return ("", []) }
        let each = "(" + columns.map { "\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ") + ")"
        let patterns = words.flatMap { word in
            let escaped = word.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_")
            return [String](repeating: "%" + escaped + "%", count: columns.count)
        }
        return (" WHERE " + [String](repeating: each, count: words.count).joined(separator: " AND "), StatementArguments(patterns))
    }

    public func cookieSets() async throws -> [CookieSetItem] {
        try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT domain, cookies, count, source FROM browser_cookie_set").map { CookieSetItem(domain: $0["domain"], cookies: $0["cookies"], count: $0["count"], source: $0["source"]) }
        }
    }

    public func counts() async throws -> BrowserDataCounts {
        try await database.reader.read { db in
            var counts = BrowserDataCounts()
            counts.bookmarks = try Int.fetchOne(db, sql: "SELECT count(*) FROM browser_bookmark") ?? 0
            counts.history = try Int.fetchOne(db, sql: "SELECT count(*) FROM browser_history") ?? 0
            let cookies = try Row.fetchOne(db, sql: "SELECT count(*) AS domains, coalesce(sum(count), 0) AS total FROM browser_cookie_set")
            counts.cookieDomains = cookies?["domains"] ?? 0
            counts.cookies = cookies?["total"] ?? 0
            return counts
        }
    }

    /// Deletes every row. The triggers queue a delete for each synced record, so the other devices lose them too.
    public func clear() async throws {
        try await database.writer.mappedWrite { db in
            for table in ["browser_bookmark", "browser_history", "browser_cookie_set"] { try db.execute(sql: "DELETE FROM \(table)") }
        }
    }

    /// Fires on every write to the three tables, for a screen that shows the counts.
    public func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = DatabaseRegionObservation(tracking: Table("browser_bookmark").all(), Table("browser_history").all(), Table("browser_cookie_set").all())
            let cancellable = observation.start(in: database.writer, onError: { _ in continuation.finish() }, onChange: { _ in continuation.yield() })
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }
}
