import Foundation
import GRDB
import RChat
import RHome
import RMCP
import Testing
@testable import RStore

private let legacyServers = [
    MCPServerConfig(name: "files", transport: .stdio, command: "/usr/local/bin/files", args: ["--stdio"], env: ["TOKEN": "${TOKEN}"], enabled: false),
    MCPServerConfig(name: "remote", transport: .http, url: "https://example.com/mcp", headers: ["Authorization": "Bearer x"], protocolVersion: "2026-07-28")
]

/// An old-layout database (with the `setting` table) whose chats and settings live only in the -wal file while its connection is open.
private func makeLegacy(in root: URL) async throws -> (directory: URL, database: RickDatabase, segment: String) {
    let directory = root.appendingPathComponent("legacy", isDirectory: true)
    let database = try await RickDatabase.open(directory: directory)
    let session = Session(), segment = Segment(sessionId: session.id)
    try await database.writer.write { db in
        try session.insert(db); try segment.insert(db)
        try MessageRecord(segmentId: segment.id, seq: 0, role: .user, status: .complete, contentJson: "from the wal").insert(db)
        try db.execute(sql: "CREATE TABLE setting (key TEXT PRIMARY KEY, value_json TEXT NOT NULL)")
        try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v3_drop_setting'")
        for (key, json) in [("session_gap_minutes", "60"), ("custom_instructions", "\"be brief\""),
                            ("computer_use_enabled", "true"), ("disabled_skills", "[\"old\"]"), ("unknown_key", "1"),
                            ("mcp_servers", String(decoding: try JSONEncoder().encode(legacyServers), as: UTF8.self))] {
            try db.execute(sql: "INSERT INTO setting VALUES (?, ?)", arguments: [key, json])
        }
    }
    let skill = directory.appendingPathComponent("Skills/greeter", isDirectory: true)
    try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
    try "---\nname: greeter\ndescription: Says hi\n---\nSay hi.".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    return (directory, database, segment.id)
}

/// Counts chats in the main file alone, as a raw file copy would see them.
private func mainFileMessageCount(of url: URL) throws -> Int {
    let copy = url.deletingLastPathComponent().appendingPathComponent("main-only.sqlite")
    try FileManager.default.copyItem(at: url, to: copy)
    defer { try? FileManager.default.removeItem(at: copy) }
    return try DatabaseQueue(path: copy.path).read { try $0.tableExists("message") ? try MessageRecord.fetchCount($0) : 0 }
}

@Test func migrationCopiesWalOnlyChatsMovesSettingsAndIsIdempotent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-migration-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = try await makeLegacy(in: root)
    let oldFile = legacy.directory.appendingPathComponent(RickHome.databaseName)
    #expect(try mainFileMessageCount(of: oldFile) == 0)
    let home = RickHome(root: root.appendingPathComponent("home", isDirectory: true))

    let migrated = try await RickMigration.run(home: home, legacy: legacy.directory)
    #expect(try await migrated.reader.read { try MessageRecord.fetchOne($0)?.contentJson } == "from the wal")
    #expect(try await migrated.reader.read { try MessageRecord.fetchCount($0) } == 1)
    #expect(FileManager.default.fileExists(atPath: home.database.path))
    #expect(FileManager.default.fileExists(atPath: home.skills.appendingPathComponent("greeter/SKILL.md").path))

    let settings = try RickSettings.decode(Data(contentsOf: home.settings))
    #expect(settings.sessionGapMinutes == 60)
    #expect(settings.customInstructions == "be brief")
    #expect(settings.disabledSkills == ["old"])
    #expect(try MCPServerConfig.decodeFile(Data(contentsOf: home.mcp)) == legacyServers.sorted { $0.name < $1.name })

    #expect(try await legacy.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM setting") } == 6)
    #expect(try await migrated.reader.read { try !$0.tableExists("setting") })
    #expect(try await legacy.database.reader.read { try MessageRecord.fetchCount($0) } == 1)

    try await migrated.writer.write { _ = try MessageRecord.deleteAll($0) }
    let settingsBefore = try Data(contentsOf: home.settings)
    let againUntouched = try await RickMigration.run(home: home, legacy: legacy.directory)
    #expect(try Data(contentsOf: home.settings) == settingsBefore)
    #expect(try await againUntouched.reader.read { try MessageRecord.fetchCount($0) } == 0)
    try Data(#"{"session_gap_minutes": 5}"#.utf8).write(to: home.settings)
    let mcpBefore = try Data(contentsOf: home.mcp)
    let again = try await RickMigration.run(home: home, legacy: legacy.directory)
    #expect(try await again.reader.read { try MessageRecord.fetchCount($0) } == 0)
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).sessionGapMinutes == 5)
    #expect(try Data(contentsOf: home.mcp) == mcpBefore)
    #expect(!FileManager.default.fileExists(atPath: home.database.appendingPathExtension("partial").path))
}

@Test func migrationCopiesCleanlyClosedWalDatabaseWithoutSidecars() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-migration-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = try await makeLegacy(in: root)
    try legacy.database.writer.close()
    let oldFile = legacy.directory.appendingPathComponent(RickHome.databaseName)
    try DatabaseQueue(path: oldFile.path).close()
    for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: oldFile.path + suffix) }
    #expect(try mainFileMessageCount(of: oldFile) == 1)
    let home = RickHome(root: root.appendingPathComponent("home", isDirectory: true))

    let migrated = try await RickMigration.run(home: home, legacy: legacy.directory)
    #expect(FileManager.default.fileExists(atPath: home.database.path))
    #expect(try await migrated.reader.read { try MessageRecord.fetchOne($0)?.contentJson } == "from the wal")
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).sessionGapMinutes == 60)
}

@Test func deletedSettingsFileResetsToDefaultsWithoutReimporting() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-migration-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = try await makeLegacy(in: root)
    let home = RickHome(root: root.appendingPathComponent("home", isDirectory: true))
    _ = try await RickMigration.run(home: home, legacy: legacy.directory)
    try FileManager.default.removeItem(at: home.settings)
    try FileManager.default.removeItem(at: home.mcp)

    _ = try await RickMigration.run(home: home, legacy: legacy.directory)
    #expect(!FileManager.default.fileExists(atPath: home.settings.path))
    #expect(!FileManager.default.fileExists(atPath: home.mcp.path))
}

@Test func failedCopyKeepsUsingTheOldDatabase() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-migration-\(UUID().uuidString)", isDirectory: true)
    let home = RickHome(root: root.appendingPathComponent("home", isDirectory: true))
    defer { chmod(home.data.path, 0o755); try? FileManager.default.removeItem(at: root) }
    let legacy = try await makeLegacy(in: root)
    try home.prepare()
    chmod(home.data.path, 0o555)

    let database = try await RickMigration.run(home: home, legacy: legacy.directory)
    #expect(try await database.reader.read { try MessageRecord.fetchOne($0)?.contentJson } == "from the wal")
    #expect(!FileManager.default.fileExists(atPath: home.database.path))
    #expect(try RickSettings.decode(Data(contentsOf: home.settings)).sessionGapMinutes == 60)
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM setting") } == 6)
}

@Test func freshInstallCreatesNoSettingsFilesAndAnEmptyDatabase() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-migration-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = RickHome(root: root)
    let database = try await RickMigration.run(home: home, legacy: root.appendingPathComponent("missing"))
    #expect(try await database.reader.read { try MessageRecord.fetchCount($0) } == 0)
    #expect(!FileManager.default.fileExists(atPath: home.settings.path))
}

@Test func theTasksTableHasNoTargetColumnAndKeepsItsRows() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue, upTo: "v20_task_target")
    try queue.write { try $0.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at, target) VALUES ('t1', 'chat', 'x', 'running', '', '', 0, 0, 0, 1, 1, 'old')") }
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue)
    #expect(try queue.read { try $0.columns(in: "tasks").map(\.name) }.contains("target") == false)
    #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tasks") } == 1)
}

@Test func anUnreadableDatabaseIsSetAsideAndAFreshOneOpens() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(RickHome.databaseName)
    try Data(repeating: 0x41, count: 4096).write(to: file)
    let database = try await RickDatabase.open(directory: directory)
    try await database.close()
    let kept = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".corrupt-") }
    #expect(kept.count == 1)
}
