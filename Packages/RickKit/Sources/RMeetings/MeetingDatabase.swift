import Foundation
import GRDB
import RHome

/// `meetings.sqlite`, its own pool, owner-only folder, out of Spotlight and backups.
public final class MeetingDatabase: Sendable {
    public static let fileName = "meetings.sqlite"
    public let writer: any DatabaseWriter

    static var configuration: Configuration {
        var configuration = Configuration()
        configuration.qos = .utility
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        return configuration
    }

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// Opens `directory/meetings.sqlite`, creating the folder owner-only. Blocking GRDB work runs on a dispatch thread.
    public static func open(directory: URL) async throws -> MeetingDatabase {
        try await offCooperativePool {
            try prepareFolder(directory)
            let path = directory.appendingPathComponent(fileName).path
            do { return try MeetingDatabase(writer: DatabasePool(path: path, configuration: configuration)) }
            catch let error as DatabaseError where [.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode) {
                RickHome.setAsideCorruptDatabase(atPath: path)
                return try MeetingDatabase(writer: DatabasePool(path: path, configuration: configuration))
            }
        }
    }

    public static func inMemory() throws -> MeetingDatabase { try MeetingDatabase(writer: DatabaseQueue(configuration: configuration)) }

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
        migrator.registerMigration("v1_meetings") { db in
            try db.execute(sql: """
                CREATE TABLE meetings (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    bundle_id TEXT,
                    event_id TEXT,
                    started_at INTEGER NOT NULL,
                    ended_at INTEGER,
                    state TEXT NOT NULL CHECK (state IN ('recording', 'transcribing', 'summarizing', 'done', 'failed')),
                    stop_reason TEXT,
                    summary TEXT,
                    note TEXT
                );
                CREATE INDEX meetings_started ON meetings (started_at);

                CREATE TABLE audio_files (
                    id INTEGER PRIMARY KEY,
                    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
                    channel TEXT NOT NULL CHECK (channel IN ('me', 'them')),
                    file TEXT NOT NULL,
                    offset_ms INTEGER NOT NULL,
                    device TEXT
                );
                CREATE INDEX audio_files_meeting ON audio_files (meeting_id, offset_ms);

                CREATE TABLE lines (
                    id INTEGER PRIMARY KEY,
                    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
                    channel TEXT NOT NULL CHECK (channel IN ('me', 'them')),
                    start_ms INTEGER NOT NULL,
                    end_ms INTEGER NOT NULL,
                    text TEXT NOT NULL
                );
                CREATE INDEX lines_meeting ON lines (meeting_id, start_ms);

                CREATE VIRTUAL TABLE lines_fts USING fts5(
                    text, content = 'lines', content_rowid = 'id', tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER lines_fts_insert AFTER INSERT ON lines BEGIN
                    INSERT INTO lines_fts (rowid, text) VALUES (new.id, new.text);
                END;
                CREATE TRIGGER lines_fts_delete AFTER DELETE ON lines BEGIN
                    INSERT INTO lines_fts (lines_fts, rowid, text) VALUES ('delete', old.id, old.text);
                END;
                CREATE TRIGGER lines_fts_update AFTER UPDATE OF text ON lines BEGIN
                    INSERT INTO lines_fts (lines_fts, rowid, text) VALUES ('delete', old.id, old.text);
                    INSERT INTO lines_fts (rowid, text) VALUES (new.id, new.text);
                END;

                CREATE TABLE action_items (
                    id INTEGER PRIMARY KEY,
                    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
                    text TEXT NOT NULL,
                    owner TEXT CHECK (owner IN ('me', 'them')),
                    due TEXT,
                    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reminder_added', 'dismissed')),
                    reminder_id TEXT
                );
                CREATE INDEX action_items_meeting ON action_items (meeting_id);

                CREATE TABLE proposed_facts (
                    id INTEGER PRIMARY KEY,
                    meeting_id TEXT NOT NULL REFERENCES meetings (id) ON DELETE CASCADE,
                    fact TEXT NOT NULL,
                    quote TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'saved', 'dismissed'))
                );
                CREATE INDEX proposed_facts_meeting ON proposed_facts (meeting_id);
                """)
        }
        return migrator
    }
}
