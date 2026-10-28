import Foundation
import GRDB
import RHome

public final class RickDatabase: Sendable {
    public let writer: any DatabaseWriter
    public var reader: any DatabaseReader { writer }
    private init(writer: any DatabaseWriter, keepsSettingTable: Bool = false) throws {
        self.writer = writer
        try Self.migrator(keepsSettingTable: keepsSettingTable).migrate(writer)
    }
    /// `keepsSettingTable` leaves the legacy `setting` table in place for a database Rick does not own.
    public static func open(directory: URL, keepsSettingTable: Bool = false) throws -> RickDatabase {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try RickDatabase(writer: DatabasePool(path: directory.appendingPathComponent(RickHome.databaseName).path), keepsSettingTable: keepsSettingTable)
    }
    public static func inMemory() throws -> RickDatabase { try RickDatabase(writer: DatabaseQueue()) }
    private static func migrator(keepsSettingTable: Bool) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_chat") { db in
            try db.create(table: "session") { t in
                t.primaryKey("id", .text)
                t.column("created_at", .datetime).notNull()
                t.column("archived_at", .datetime)
            }
            try db.create(table: "segment") { t in
                t.primaryKey("id", .text)
                t.column("session_id", .text).notNull()
                    .references("session", onDelete: .cascade)
                t.column("started_at", .datetime).notNull()
                t.column("ended_at", .datetime)
                t.column("title", .text)
                t.column("summary", .text)
                t.column("close_reason", .text) // idle | topic_shift | manual | shutdown
            }
            try db.create(table: "message") { t in
                t.primaryKey("id", .text)
                t.column("segment_id", .text).notNull()
                    .references("segment", onDelete: .cascade)
                t.column("seq", .integer).notNull()
                t.column("role", .text).notNull() // user | assistant | system | tool
                t.column("status", .text).notNull() // streaming | complete | aborted | error
                t.column("content_json", .text).notNull()
                t.column("run_id", .text)
                t.column("model", .text)
                t.column("provider", .text)
                t.column("input_tokens", .integer)
                t.column("output_tokens", .integer)
                t.column("created_at", .datetime).notNull()
                t.column("active", .boolean).notNull().defaults(to: true)
                t.column("kind", .text).notNull().defaults(to: "chat")
                t.uniqueKey(["segment_id", "seq"])
            }
            try db.create(table: "setting") { t in
                t.primaryKey("key", .text)
                t.column("value_json", .text).notNull()
            }

        }
        migrator.registerMigration("v2_apple_local_only") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS provider_account")
            try db.execute(sql: "DELETE FROM setting WHERE key IN ('chat_model', 'role_assignments')")
        }
        if !keepsSettingTable {
            migrator.registerMigration("v3_drop_setting") { db in
                try db.execute(sql: "DROP TABLE IF EXISTS setting")
            }
        }
        return migrator
    }
}
