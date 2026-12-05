import Foundation
import GRDB
import RHome

/// `sources.sqlite`: the local indexes of the personal sources and the graph built from them, wiped on its own schedule.
public final class SourceDatabase: Sendable {
    public static let fileName = "sources.sqlite"
    public let writer: any DatabaseWriter

    static var configuration: Configuration {
        var configuration = Configuration()
        configuration.qos = .utility
        configuration.prepareDatabase { db in
            if !db.configuration.readonly { try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL") }
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        return configuration
    }

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// Opens `directory/sources.sqlite`, creating the folder owner-only and out of Spotlight and backups. Blocking GRDB work runs on a dispatch thread.
    public static func open(directory: URL) async throws -> SourceDatabase {
        try await offCooperativePool {
            SQLiteAccess.sweepStaleCopies()
            try prepareFolder(directory)
            let path = directory.appendingPathComponent(fileName).path
            do { return try SourceDatabase(writer: DatabasePool(path: path, configuration: configuration)) }
            catch let error as DatabaseError where [.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode) {
                RickHome.setAsideCorruptDatabase(atPath: path)
                return try SourceDatabase(writer: DatabasePool(path: path, configuration: configuration))
            }
        }
    }

    public static func inMemory() throws -> SourceDatabase { try SourceDatabase(writer: DatabaseQueue(configuration: configuration)) }

    /// After this every call throws instead of writing, so nothing recreates files once the data folder is erased. Closing twice is fine.
    public func close() async throws { try await Self.offCooperativePool { [writer] in try writer.close() } }

    static func offCooperativePool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static func prepareFolder(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let marker = directory.appendingPathComponent(".metadata_never_index")
        if !FileManager.default.fileExists(atPath: marker.path) { FileManager.default.createFile(atPath: marker.path, contents: nil) }
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    /// An external-content FTS5 table over `table` and the triggers that keep it level with inserts and deletes. Rows are never updated.
    private static func fts(_ table: String, _ columns: String) -> String {
        let new = columns.split(separator: ",").map { "new.\($0.trimmingCharacters(in: .whitespaces))" }.joined(separator: ", ")
        let old = new.replacing("new.", with: "old.")
        return """
            CREATE VIRTUAL TABLE \(table)_fts USING fts5(\(columns), content = '\(table)', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2');
            CREATE TRIGGER \(table)_fts_insert AFTER INSERT ON \(table) BEGIN
                INSERT INTO \(table)_fts (rowid, \(columns)) VALUES (new.id, \(new));
            END;
            CREATE TRIGGER \(table)_fts_delete AFTER DELETE ON \(table) BEGIN
                INSERT INTO \(table)_fts (\(table)_fts, rowid, \(columns)) VALUES ('delete', old.id, \(old));
            END;
            """
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_sources") { db in
            try db.execute(sql: """
                CREATE TABLE cursors (key TEXT PRIMARY KEY, value INTEGER NOT NULL);

                CREATE TABLE browser (
                    id INTEGER PRIMARY KEY,
                    browser TEXT NOT NULL,
                    ts INTEGER NOT NULL,
                    host TEXT NOT NULL,
                    title TEXT NOT NULL,
                    url TEXT NOT NULL
                );
                CREATE INDEX browser_ts ON browser (ts);
                \(fts("browser", "title, url"))

                CREATE TABLE messages (
                    id INTEGER PRIMARY KEY,
                    ts INTEGER NOT NULL,
                    handle TEXT NOT NULL,
                    chat TEXT NOT NULL,
                    from_me INTEGER NOT NULL,
                    text TEXT NOT NULL
                );
                CREATE INDEX messages_ts ON messages (ts);
                \(fts("messages", "text, handle, chat"))

                CREATE TABLE mail (
                    id INTEGER PRIMARY KEY,
                    ts INTEGER NOT NULL,
                    sender TEXT NOT NULL,
                    subject TEXT NOT NULL,
                    mailbox TEXT NOT NULL
                );
                CREATE INDEX mail_ts ON mail (ts);
                \(fts("mail", "subject, sender"))

                CREATE TABLE visits (
                    start_ts INTEGER NOT NULL,
                    place_key TEXT NOT NULL,
                    end_ts INTEGER NOT NULL,
                    PRIMARY KEY (start_ts, place_key)
                );
                CREATE INDEX visits_end ON visits (end_ts);

                CREATE TABLE health_days (
                    day INTEGER PRIMARY KEY,
                    steps INTEGER NOT NULL,
                    sleep_minutes INTEGER NOT NULL,
                    workouts INTEGER NOT NULL,
                    workout_minutes INTEGER NOT NULL
                );

                CREATE TABLE entities (
                    id INTEGER PRIMARY KEY,
                    kind TEXT NOT NULL CHECK (kind IN ('person', 'place', 'topic', 'habit')),
                    name TEXT NOT NULL,
                    count INTEGER NOT NULL,
                    first_ts INTEGER NOT NULL,
                    last_ts INTEGER NOT NULL,
                    origins INTEGER NOT NULL,
                    resolved INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX entities_kind ON entities (kind, last_ts);
                CREATE INDEX entities_unresolved ON entities (id) WHERE resolved = 0 AND kind = 'person';

                CREATE TABLE entity_keys (
                    key TEXT PRIMARY KEY,
                    entity_id INTEGER NOT NULL REFERENCES entities (id) ON DELETE CASCADE
                );
                CREATE INDEX entity_keys_entity ON entity_keys (entity_id);

                CREATE TABLE entity_names (
                    name TEXT NOT NULL,
                    entity_id INTEGER NOT NULL REFERENCES entities (id) ON DELETE CASCADE,
                    PRIMARY KEY (name, entity_id)
                ) WITHOUT ROWID;
                CREATE INDEX entity_names_entity ON entity_names (entity_id);

                CREATE TABLE edges (
                    a INTEGER NOT NULL REFERENCES entities (id) ON DELETE CASCADE,
                    b INTEGER NOT NULL REFERENCES entities (id) ON DELETE CASCADE,
                    count INTEGER NOT NULL,
                    last_ts INTEGER NOT NULL,
                    PRIMARY KEY (a, b),
                    CHECK (a < b)
                ) WITHOUT ROWID;
                CREATE INDEX edges_b ON edges (b);

                CREATE TABLE habit_offers (
                    key TEXT PRIMARY KEY,
                    state TEXT NOT NULL CHECK (state IN ('offered', 'accepted', 'dismissed')),
                    at INTEGER NOT NULL
                );
                """)
        }
        migrator.registerMigration("v2_drop_screen_origin") { db in
            try db.execute(sql: "UPDATE entities SET origins = origins & ~64; DELETE FROM entities WHERE origins = 0; DELETE FROM cursors WHERE key = 'digest'")
        }
        migrator.registerMigration("v3_attention") { db in
            try db.execute(sql: """
                CREATE TABLE attention_matters (
                    key TEXT PRIMARY KEY,
                    kind TEXT NOT NULL CHECK (kind IN ('reply', 'prep', 'conflict')),
                    origin TEXT NOT NULL,
                    ref TEXT NOT NULL,
                    person_key TEXT,
                    title TEXT NOT NULL,
                    summary TEXT NOT NULL,
                    state TEXT NOT NULL CHECK (state IN ('candidate', 'open', 'nudged', 'done', 'resolved', 'dismissed', 'expired')),
                    revision INTEGER NOT NULL,
                    evidence_sig TEXT NOT NULL,
                    judged_sig TEXT,
                    score REAL NOT NULL,
                    due_ts INTEGER,
                    next_check INTEGER NOT NULL,
                    first_ts INTEGER NOT NULL,
                    last_ts INTEGER NOT NULL,
                    notified_rev INTEGER NOT NULL DEFAULT 0,
                    notified_ts INTEGER,
                    material_change TEXT
                );
                CREATE INDEX attention_due ON attention_matters (state, next_check);
                CREATE INDEX attention_ref ON attention_matters (origin, ref);
                CREATE INDEX messages_chat_ts ON messages (chat, ts);
                """)
        }
        migrator.registerMigration("v4_mail_conversation") { db in
            try db.execute(sql: """
                ALTER TABLE mail ADD COLUMN conversation_id INTEGER;
                CREATE INDEX mail_conversation ON mail (conversation_id, ts) WHERE conversation_id IS NOT NULL;
                """)
        }
        migrator.registerMigration("v5_drop_habit_offers") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS habit_offers")
        }
        return migrator
    }
}

extension SourceDatabase {
    static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }
    static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    func cursor(_ key: String) async throws -> Int64? {
        try await writer.read { try Int64.fetchOne($0, sql: "SELECT value FROM cursors WHERE key = ?", arguments: [key]) }
    }

    static func setCursor(_ db: Database, _ key: String, _ value: Int64) throws {
        try db.execute(sql: "INSERT INTO cursors (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value", arguments: [key, value])
    }

    func setCursor(_ key: String, _ value: Int64) async throws {
        try await writer.write { try Self.setCursor($0, key, value) }
    }

    private static let timed = [PersonalSource.browser: ("browser", "ts"), .messages: ("messages", "ts"), .mail: ("mail", "ts"), .location: ("visits", "end_ts")]

    /// Drops indexed rows older than `cutoff`, then the people, places and topics not seen since. O(rows removed log N). Reclaims the space.
    func purge(before cutoff: Date) async throws {
        let at = Self.seconds(cutoff)
        try await writer.write { db in
            for (table, column) in Self.timed.values { try db.execute(sql: "DELETE FROM \(table) WHERE \(column) < ?", arguments: [at]) }
            try db.execute(sql: "DELETE FROM health_days WHERE day < ?", arguments: [at])
            try db.execute(sql: "DELETE FROM entities WHERE last_ts < ?", arguments: [at])
            try db.execute(sql: "DELETE FROM attention_matters WHERE last_ts < ?", arguments: [at])
            try db.execute(sql: """
                DELETE FROM entities WHERE id IN (SELECT id FROM entities ORDER BY count ASC, last_ts ASC LIMIT max((SELECT count(*) FROM entities) - ?, 0))
                """, arguments: [PersonalGraph.entityLimit])
        }
        try await reclaim()
    }

    /// Deletes everything one source indexed and forgets that it taught Rick about any person, place or topic that nothing else taught it about.
    func wipe(_ source: PersonalSource) async throws {
        try await writer.write { db in
            switch source {
            case .browser: try db.execute(sql: "DELETE FROM browser; DELETE FROM cursors WHERE key LIKE 'browser:%'")
            case .messages: try db.execute(sql: "DELETE FROM messages; DELETE FROM attention_matters WHERE origin = 'messages'; DELETE FROM cursors WHERE key IN ('messages', 'attention:messages', 'attention:commit')")
            case .mail: try db.execute(sql: "DELETE FROM mail; DELETE FROM attention_matters WHERE origin = 'mail'; DELETE FROM cursors WHERE key IN ('mail', 'attention:mail')")
            case .location: try db.execute(sql: "DELETE FROM visits")
            case .health: try db.execute(sql: "DELETE FROM health_days")
            }
            try db.execute(sql: "UPDATE entities SET origins = origins & ~?", arguments: [source.origin.bit])
            try db.execute(sql: "DELETE FROM entities WHERE origins = 0")
        }
        try await reclaim()
    }

    /// Deletes every row of every table, the cursors included, so the next pass starts over.
    func wipeAll() async throws {
        try await writer.write { db in
            for table in ["browser", "messages", "mail", "visits", "health_days", "edges", "entity_names", "entity_keys", "entities", "attention_matters", "cursors"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        try await reclaim()
    }

    private func reclaim() async throws {
        try await writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA incremental_vacuum") }
    }
}
