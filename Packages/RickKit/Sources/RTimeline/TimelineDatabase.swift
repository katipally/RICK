import Foundation
import GRDB

/// `timeline.sqlite`, opened like `RickDatabase` but separate from it: it grows with the screen, not with chats, and is wiped on its own schedule.
public final class TimelineDatabase: Sendable {
    public static let fileName = "timeline.sqlite"
    public let writer: any DatabaseWriter

    static var configuration: Configuration {
        var configuration = Configuration()
        configuration.qos = .utility
        configuration.prepareDatabase { db in
            // Only a file that has no tables yet takes this; an existing file keeps its mode. Readers are read-only and cannot set it.
            if !db.configuration.readonly { try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL") }
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        return configuration
    }

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// Opens `directory/timeline.sqlite`, creating the folder owner-only and out of Spotlight and backups. Blocking GRDB work runs on a dispatch thread.
    public static func open(directory: URL) async throws -> TimelineDatabase {
        try await offCooperativePool {
            try prepareFolder(directory)
            return try TimelineDatabase(writer: DatabasePool(path: directory.appendingPathComponent(fileName).path, configuration: configuration))
        }
    }

    public static func inMemory() throws -> TimelineDatabase { try TimelineDatabase(writer: DatabaseQueue(configuration: configuration)) }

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

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_timeline") { db in
            try db.execute(sql: """
                CREATE TABLE chunks (
                    id INTEGER PRIMARY KEY,
                    path TEXT NOT NULL UNIQUE,
                    start_ts INTEGER NOT NULL,
                    end_ts INTEGER NOT NULL,
                    frame_count INTEGER NOT NULL,
                    bytes INTEGER NOT NULL
                );
                CREATE INDEX chunks_end ON chunks (end_ts);

                CREATE TABLE segments (
                    id INTEGER PRIMARY KEY,
                    kind TEXT NOT NULL DEFAULT 'normal' CHECK (kind IN ('normal', 'gap')),
                    gap_reason TEXT,
                    bundle_id TEXT NOT NULL,
                    app_name TEXT NOT NULL,
                    window_title TEXT NOT NULL DEFAULT '',
                    url TEXT,
                    display_id INTEGER NOT NULL,
                    start_ts INTEGER NOT NULL,
                    end_ts INTEGER NOT NULL,
                    digest TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX segments_time ON segments (start_ts, end_ts);
                CREATE INDEX segments_app ON segments (bundle_id, start_ts);

                CREATE TABLE segment_vectors (
                    segment_id INTEGER PRIMARY KEY REFERENCES segments (id) ON DELETE CASCADE,
                    revision TEXT NOT NULL,
                    dim INTEGER NOT NULL,
                    vector BLOB NOT NULL
                );

                CREATE TABLE frames (
                    id INTEGER PRIMARY KEY,
                    ts INTEGER NOT NULL,
                    segment_id INTEGER NOT NULL REFERENCES segments (id) ON DELETE CASCADE,
                    trigger TEXT NOT NULL,
                    text TEXT,
                    text_source TEXT NOT NULL DEFAULT 'none' CHECK (text_source IN ('ax', 'ocr', 'none')),
                    width INTEGER NOT NULL,
                    height INTEGER NOT NULL,
                    still TEXT,
                    chunk_id INTEGER REFERENCES chunks (id),
                    ordinal INTEGER,
                    pts_ms INTEGER,
                    CHECK (still IS NOT NULL OR chunk_id IS NOT NULL)
                );
                CREATE INDEX frames_ts ON frames (ts);
                CREATE INDEX frames_segment ON frames (segment_id, ts);
                CREATE INDEX frames_chunk ON frames (chunk_id) WHERE chunk_id IS NOT NULL;
                CREATE INDEX frames_pending ON frames (ts) WHERE still IS NOT NULL;

                CREATE VIRTUAL TABLE frames_fts USING fts5(
                    text, content = 'frames', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER frames_fts_insert AFTER INSERT ON frames WHEN new.text IS NOT NULL BEGIN
                    INSERT INTO frames_fts (rowid, text) VALUES (new.id, new.text);
                END;
                CREATE TRIGGER frames_fts_delete AFTER DELETE ON frames WHEN old.text IS NOT NULL BEGIN
                    INSERT INTO frames_fts (frames_fts, rowid, text) VALUES ('delete', old.id, old.text);
                END;
                CREATE TRIGGER frames_fts_update AFTER UPDATE OF text ON frames BEGIN
                    INSERT INTO frames_fts (frames_fts, rowid, text) SELECT 'delete', old.id, old.text WHERE old.text IS NOT NULL;
                    INSERT INTO frames_fts (rowid, text) SELECT new.id, new.text WHERE new.text IS NOT NULL;
                END;
                """)
        }
        migrator.registerMigration("v2_chunk_failures") { db in
            try db.execute(sql: "ALTER TABLE frames ADD COLUMN chunk_failures INTEGER NOT NULL DEFAULT 0")
        }
        // Lets `segments(in:)` start its index range one longest-segment before the interval instead of at the first segment ever stored.
        migrator.registerMigration("v3_segment_span") { db in
            try db.execute(sql: """
                CREATE TABLE segment_span (span INTEGER NOT NULL);
                INSERT INTO segment_span (span) SELECT coalesce(max(end_ts - start_ts), 0) FROM segments;
                CREATE TRIGGER segments_span AFTER UPDATE OF start_ts, end_ts ON segments WHEN new.end_ts - new.start_ts > (SELECT span FROM segment_span) BEGIN
                    UPDATE segment_span SET span = new.end_ts - new.start_ts;
                END;
                """)
        }
        // The screen digest: one row per closed hour, the items found in it, and the cursor of how far the pass has read. Retention and every delete path clear them with the frames.
        migrator.registerMigration("v4_digests") { db in
            try db.execute(sql: """
                CREATE TABLE digests (
                    id INTEGER PRIMARY KEY,
                    start_ts INTEGER NOT NULL UNIQUE,
                    end_ts INTEGER NOT NULL,
                    created_ts INTEGER NOT NULL,
                    summary TEXT NOT NULL,
                    topics TEXT NOT NULL,
                    apps TEXT NOT NULL,
                    search_text TEXT NOT NULL
                );

                CREATE TABLE digest_items (
                    id TEXT PRIMARY KEY,
                    digest_id INTEGER NOT NULL REFERENCES digests (id) ON DELETE CASCADE,
                    kind TEXT NOT NULL CHECK (kind IN ('person', 'project', 'deadline', 'promise', 'openLoop', 'error', 'other')),
                    text TEXT NOT NULL,
                    quote TEXT NOT NULL,
                    confidence REAL NOT NULL,
                    due_ts INTEGER,
                    segment_id INTEGER NOT NULL REFERENCES segments (id) ON DELETE CASCADE,
                    frame_id INTEGER REFERENCES frames (id) ON DELETE SET NULL,
                    bundle_id TEXT NOT NULL,
                    app_name TEXT NOT NULL,
                    ts INTEGER NOT NULL
                );
                CREATE INDEX digest_items_ts ON digest_items (ts, kind);
                CREATE INDEX digest_items_digest ON digest_items (digest_id);
                CREATE INDEX digest_items_segment ON digest_items (segment_id);
                CREATE INDEX digest_items_frame ON digest_items (frame_id) WHERE frame_id IS NOT NULL;

                CREATE VIRTUAL TABLE digests_fts USING fts5(
                    search_text, content = 'digests', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER digests_fts_insert AFTER INSERT ON digests BEGIN
                    INSERT INTO digests_fts (rowid, search_text) VALUES (new.id, new.search_text);
                END;
                CREATE TRIGGER digests_fts_delete AFTER DELETE ON digests BEGIN
                    INSERT INTO digests_fts (digests_fts, rowid, search_text) VALUES ('delete', old.id, old.search_text);
                END;

                CREATE TABLE digest_cursor (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    through_ts INTEGER NOT NULL
                );
                """)
        }
        // What the on-device model saw in a segment's picture. NULL means not looked at yet, empty means looked at and nothing to keep, so a segment is described once.
        migrator.registerMigration("v5_captions") { db in
            try db.execute(sql: """
                ALTER TABLE segments ADD COLUMN caption TEXT;

                CREATE VIRTUAL TABLE segments_fts USING fts5(
                    caption, content = 'segments', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER segments_fts_delete AFTER DELETE ON segments WHEN old.caption IS NOT NULL BEGIN
                    INSERT INTO segments_fts (segments_fts, rowid, caption) VALUES ('delete', old.id, old.caption);
                END;
                CREATE TRIGGER segments_fts_update AFTER UPDATE OF caption ON segments BEGIN
                    INSERT INTO segments_fts (segments_fts, rowid, caption) SELECT 'delete', old.id, old.caption WHERE old.caption IS NOT NULL;
                    INSERT INTO segments_fts (rowid, caption) SELECT new.id, new.caption WHERE new.caption IS NOT NULL;
                END;
                """)
        }
        return migrator
    }
}
