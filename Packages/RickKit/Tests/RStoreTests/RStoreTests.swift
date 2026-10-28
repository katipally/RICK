import Foundation
import GRDB
import Testing
@testable import RStore

@Test func schemaContainsOnlyChatAndSettingsTables() async throws {
    let store = try RickDatabase.inMemory()
    let tables = try await store.reader.read { db in
        try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'")
    }
    for name in ["session", "segment", "message", "setting"] { #expect(tables.contains(name)) }
    for name in ["provider_account", "memory", "run", "tool_call", "screen_frame", "cron_task", "knowledge_entity"] { #expect(!tables.contains(name)) }
}

@Test func conversationSurvivesReopeningDatabase() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let session = Session()
    let segment = Segment(sessionId: session.id)
    let message = MessageRecord(segmentId: segment.id, seq: 0, role: .user, status: .complete, contentJson: "hello")
    do {
        let store = try RickDatabase.open(directory: path)
        try await store.writer.write { db in
            try session.insert(db); try segment.insert(db); try message.insert(db)
        }
    }
    let reopened = try RickDatabase.open(directory: path)
    let fetched = try await reopened.reader.read { try MessageRecord.fetchOne($0, key: message.id) }
    #expect(fetched?.contentJson == "hello")
    #expect(fetched?.active == true)
    #expect(fetched?.kind == "chat")
    #expect(FileManager.default.fileExists(atPath: path.appendingPathComponent("rick.sqlite").path))
}

@Test func deletingConversationCascadesMessages() async throws {
    let store = try RickDatabase.inMemory()
    let session = Session()
    let segment = Segment(sessionId: session.id)
    try await store.writer.write { db in
        try session.insert(db); try segment.insert(db)
        try MessageRecord(segmentId: segment.id, seq: 0, role: .user, status: .complete, contentJson: "hello").insert(db)
        try Segment.deleteOne(db, key: segment.id)
    }
    let count = try await store.reader.read { try MessageRecord.fetchCount($0) }
    #expect(count == 0)
}

@Test func localPreferencesRoundTrip() async throws {
    let store = try RickDatabase.inMemory()
    let settings = SettingsStore(db: store)
    try await settings.set("session_gap_minutes", to: 30)
    try await settings.set("local_reply_tokens", to: 512)
    #expect(try await settings.get("session_gap_minutes", as: Int.self) == 30)
    #expect(try await settings.get("local_reply_tokens", as: Int.self) == 512)
}

@Test func upgradeRemovesProviderMetadataAndPreservesChats() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let session = Session()
    let segment = Segment(sessionId: session.id)
    do {
        let store = try RickDatabase.open(directory: path)
        try await store.writer.write { db in
            try session.insert(db); try segment.insert(db)
            try MessageRecord(segmentId: segment.id, seq: 0, role: .user, status: .complete, contentJson: "kept").insert(db)
            try db.execute(sql: "CREATE TABLE provider_account (id TEXT PRIMARY KEY)")
            try Setting(key: "chat_model", valueJson: "old provider").insert(db)
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v2_apple_local_only'")
        }
    }
    let reopened = try RickDatabase.open(directory: path)
    let result = try await reopened.reader.read { db in
        (try db.tableExists("provider_account"), try MessageRecord.fetchCount(db), try Setting.fetchOne(db, key: "chat_model"))
    }
    #expect(result.0 == false)
    #expect(result.1 == 1)
    #expect(result.2 == nil)
}
