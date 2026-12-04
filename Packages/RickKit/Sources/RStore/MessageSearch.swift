import GRDB

/// Full-text index over the prose of chat messages, kept in step with `message` by triggers so no writer can forget it.
/// FTS5 rows are keyed by `message_key.id`, a counter the table owns, because `message` has no integer key and SQLite may renumber its rowids on VACUUM.
enum MessageSearch {
    /// The `.text` blocks of a row's content, in order. A block is stored as `{"text":{"_0":"..."}}`; unparsable content has no text.
    /// The snippet marker characters become spaces so message text cannot forge a highlight.
    private static func text(of row: String) -> String {
        """
        (CASE WHEN json_valid(\(row).content_json) THEN replace(replace(COALESCE((
            SELECT group_concat(json_extract(block.value, '$.text._0'), '') FROM json_each(\(row).content_json) AS block
            WHERE json_extract(block.value, '$.text._0') IS NOT NULL), ''), char(1), ' '), char(2), ' ') ELSE '' END)
        """
    }

    private static func isSearchable(_ row: String) -> String { "\(row).active = 1 AND \(row).kind = 'chat' AND \(row).role IN ('user', 'assistant')" }

    private static let backfill = """
        INSERT INTO message_key (message_id) SELECT id FROM message;
        INSERT INTO message_fts (rowid, text)
            SELECT k.id, found.t FROM (SELECT message.id AS mid, \(text(of: "message")) AS t FROM message WHERE \(isSearchable("message"))) AS found
            JOIN message_key k ON k.message_id = found.mid WHERE found.t <> '';
        """

    private static func index(_ row: String, when settled: String = "") -> String {
        """
        INSERT INTO message_fts (rowid, text)
            SELECT k.id, found.t FROM (SELECT \(text(of: row)) AS t WHERE \(isSearchable(row))\(settled)) AS found
            JOIN message_key k ON k.message_id = \(row).id WHERE found.t <> '';
        """
    }

    static func install(in db: Database) throws {
        try db.create(virtualTable: "message_fts", using: FTS5()) { t in
            t.tokenizer = .unicode61()
            t.column("text")
        }
        try db.execute(sql: """
            CREATE TABLE message_key (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id TEXT NOT NULL UNIQUE)
            """)
        try db.execute(sql: backfill)
        try db.execute(sql: """
            CREATE TRIGGER message_search_insert AFTER INSERT ON message BEGIN
                INSERT INTO message_key (message_id) VALUES (new.id);
                \(index("new"))
            END
            """)
        try db.execute(sql: """
            CREATE TRIGGER message_search_update AFTER UPDATE OF content_json, active ON message BEGIN
                DELETE FROM message_fts WHERE rowid = (SELECT id FROM message_key WHERE message_id = new.id);
                \(index("new"))
            END
            """)
        try db.execute(sql: """
            CREATE TRIGGER message_search_delete BEFORE DELETE ON message BEGIN
                DELETE FROM message_fts WHERE rowid = (SELECT id FROM message_key WHERE message_id = old.id);
                DELETE FROM message_key WHERE message_id = old.id;
            END
            """)
    }

    /// A reply checkpoints its text about once a second while it streams; indexing waits for the update that settles its status.
    static func indexOnceSettled(in db: Database) throws {
        try db.execute(sql: "DROP TRIGGER message_search_update")
        try db.execute(sql: """
            CREATE TRIGGER message_search_update AFTER UPDATE OF content_json, active, status ON message WHEN new.status <> 'streaming' BEGIN
                DELETE FROM message_fts WHERE rowid = (SELECT id FROM message_key WHERE message_id = new.id);
                \(index("new"))
            END
            """)
    }

    /// The key row is still made for every insert, since the update trigger finds a message's index row through it.
    static func indexInsertOnceSettled(in db: Database) throws {
        try db.execute(sql: "DROP TRIGGER message_search_insert")
        try db.execute(sql: """
            CREATE TRIGGER message_search_insert AFTER INSERT ON message BEGIN
                INSERT INTO message_key (message_id) VALUES (new.id);
                \(index("new", when: " AND new.status <> 'streaming'"))
            END
            """)
    }
}
