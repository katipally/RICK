import Foundation
import GRDB
import Testing
@testable import RStore

@Test func schemaContainsOnlyChatTables() async throws {
    let store = try RickDatabase.inMemory()
    let tables = try await store.reader.read { db in
        try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'")
    }
    for name in ["session", "segment", "message"] { #expect(tables.contains(name)) }
    for name in ["setting", "provider_account", "memory", "run", "tool_call", "screen_frame", "cron_task", "knowledge_entity"] { #expect(!tables.contains(name)) }
}

@Test func conversationSurvivesReopeningDatabase() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let session = Session()
    let segment = Segment(sessionId: session.id)
    let message = MessageRecord(segmentId: segment.id, seq: 0, role: .user, status: .complete, contentJson: "hello")
    do {
        let store = try await RickDatabase.open(directory: path)
        try await store.writer.write { db in
            try session.insert(db); try segment.insert(db); try message.insert(db)
        }
    }
    let reopened = try await RickDatabase.open(directory: path)
    let fetched = try await reopened.reader.read { try MessageRecord.fetchOne($0, key: message.id) }
    #expect(fetched?.contentJson == "hello")
    #expect(fetched?.active == true)
    #expect(fetched?.kind == "chat")
    #expect(FileManager.default.fileExists(atPath: path.appendingPathComponent("rick.sqlite").path))
}

@Test func aConversationClosedForAReasonNoLongerWrittenStillLoads() async throws {
    let store = try RickDatabase.inMemory()
    let session = Session()
    var open = Segment(sessionId: session.id)
    open.closeReason = "topic_shift"
    let segment = open
    try await store.writer.write { db in try session.insert(db); try segment.insert(db) }
    let fetched = try await store.reader.read { try Segment.fetchOne($0, key: segment.id) }
    #expect(fetched?.closeReason == "topic_shift")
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

@Test func upgradeRemovesProviderMetadataAndPreservesChats() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let session = Session()
    let segment = Segment(sessionId: session.id)
    do {
        let store = try await RickDatabase.open(directory: path)
        try await store.writer.write { db in
            try session.insert(db); try segment.insert(db)
            try MessageRecord(segmentId: segment.id, seq: 0, role: .user, status: .complete, contentJson: "kept").insert(db)
            try db.execute(sql: "CREATE TABLE provider_account (id TEXT PRIMARY KEY)")
            try db.execute(sql: "CREATE TABLE setting (key TEXT PRIMARY KEY, value_json TEXT NOT NULL)")
            try db.execute(sql: "INSERT INTO setting VALUES ('chat_model', 'old provider')")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier IN ('v2_apple_local_only', 'v3_drop_setting')")
        }
    }
    let reopened = try await RickDatabase.open(directory: path)
    let result = try await reopened.reader.read { db in
        (try db.tableExists("provider_account"), try MessageRecord.fetchCount(db), try db.tableExists("setting"))
    }
    #expect(result.0 == false)
    #expect(result.1 == 1)
    #expect(result.2 == false)
}

@Test func databaseQueuesRunAtUserInitiatedSoNoSynchronousCallerWaitsOnLowerPriorityWork() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    for store in [try RickDatabase.inMemory(), try await RickDatabase.open(directory: path)] {
        #expect(store.writer.configuration.writeQoS.qosClass == .userInitiated)
        #expect(store.writer.configuration.readQoS.qosClass == .userInitiated)
    }
}

@Test func aWriteThatFindsTheDatabaseBusyOrLockedReadsAsAnActionableError() async throws {
    let database = try RickDatabase.inMemory()
    for code in [ResultCode.SQLITE_BUSY, .SQLITE_LOCKED] {
        for write in [{ try await database.writer.mappedWrite { _ in throw DatabaseError(resultCode: code, message: "database is locked") } },
                      { try await database.writer.shieldedWrite { _ in throw DatabaseError(resultCode: code, message: "database is locked") } }] {
            do { try await write(); Issue.record("the write should have thrown") } catch {
                #expect(error is DatabaseBusyError && error.localizedDescription == "Rick's database is busy in another process. Try again in a moment.", "\(error)")
            }
        }
    }
    do { try await database.writer.mappedWrite { _ in throw DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "unique") } } catch { #expect(error is DatabaseError, "other failures pass through") }
}

@Test func crashRecoveryFindsStreamingRepliesThroughTheirIndex() async throws {
    let database = try RickDatabase.inMemory()
    try await database.writer.write { db in
        let session = Session(), segment = Segment(sessionId: session.id)
        try session.insert(db); try segment.insert(db)
        for seq in 0..<50 { try MessageRecord(segmentId: segment.id, seq: seq, role: .assistant, status: seq == 7 ? .streaming : .complete, contentJson: "m").insert(db) }
    }
    let plan = try await database.reader.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM message WHERE status = 'streaming'").map { $0["detail"] as String }
    }
    #expect(plan.contains { $0.contains("message_streaming") }, "\(plan)")
}

@Test func aSingleChatFingerprintMatchesItsEntryInTheFullPass() async throws {
    let database = try RickDatabase.inMemory()
    let ids = try await database.writer.write { db -> [String] in
        let session = Session()
        try session.insert(db)
        return try (0..<3).map { chat in
            let segment = Segment(sessionId: session.id)
            try segment.insert(db)
            for seq in 0..<(chat + 2) { try MessageRecord(segmentId: segment.id, seq: seq, role: .user, status: .complete, contentJson: String(repeating: "x", count: seq + chat)).insert(db) }
            return segment.id
        }
    }
    let (all, single) = try await database.reader.read { db in (try HistoryFile.fingerprints(db), try ids.map { try HistoryFile.fingerprints(db, segment: $0) }) }
    #expect(all.count == 3)
    for (id, one) in zip(ids, single) { #expect(one == [id: all[id]!]) }
}
