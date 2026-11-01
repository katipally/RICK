import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func entry(_ n: Int, decision: AuditEntry.Decision = .allowed) -> AuditEntry {
    AuditEntry(at: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)), phase: .decided, taskID: nil, caller: "chat", tool: "mail", action: "send", risk: .externalEffect,
               summary: "Send \(n)", argsDigest: "d\(n)", decision: decision, decidedBy: "notch", result: nil, outward: true, ref: nil, undo: nil)
}

private func filled(_ count: Int) async throws -> (AuditStore, RickDatabase) {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db)
    for n in 1...count { try await store.append(entry(n)) }
    return (store, db)
}

@Test func anEmptyLogVerifiesAndHasNoHead() async throws {
    let store = AuditStore(database: try .inMemory())
    let verified = try await store.verify(), head = try await store.head(), rows = try await store.recent()
    #expect(verified.isIntact && head == nil && rows.isEmpty)
}

@Test func anUntouchedChainVerifiesAndReadsNewestFirst() async throws {
    let (store, _) = try await filled(5)
    let result = try await store.verify()
    #expect(result.isIntact && result.rows == 5)
    #expect(try await store.recent(limit: 2).map(\.entry.summary) == ["Send 5", "Send 4"])
}

@Test func theTablesRefuseEditsAndDeletes() async throws {
    let (_, db) = try await filled(2)
    #expect(throws: DatabaseError.self) { try db.writer.write { try $0.execute(sql: "UPDATE audit SET decision = 'denied' WHERE seq = 1") } }
    #expect(throws: DatabaseError.self) { try db.writer.write { try $0.execute(sql: "DELETE FROM audit WHERE seq = 1") } }
}

@Test func anEditedRowIsFoundAtThatRow() async throws {
    let (store, db) = try await filled(5)
    try await db.writer.write { db in
        try db.execute(sql: "DROP TRIGGER audit_no_update")
        try db.execute(sql: "UPDATE audit SET decision = 'denied' WHERE seq = 3")
    }
    let result = try await store.verify()
    #expect(!result.isIntact && result.brokenAt == 3)
}

@Test func aRemovedMiddleRowIsFound() async throws {
    let (store, db) = try await filled(5)
    try await db.writer.write { db in
        try db.execute(sql: "DROP TRIGGER audit_no_delete")
        try db.execute(sql: "DELETE FROM audit WHERE seq = 3")
    }
    #expect(try await store.verify().brokenAt == 4)
}

@Test func aRewrittenRowWithItsHashRecomputedStillBreaksTheNextLink() async throws {
    let (store, db) = try await filled(4)
    try await db.writer.write { db in
        try db.execute(sql: "DROP TRIGGER audit_no_update")
        try db.execute(sql: "UPDATE audit SET summary = 'Send forged', hash = ? WHERE seq = 2", arguments: [String(repeating: "a", count: 64)])
    }
    let result = try await store.verify()
    #expect(result.brokenAt == 2)
}

@Test func cuttingTheNewestRowsIsCaughtByTheKeptHead() async throws {
    let (store, db) = try await filled(4)
    let kept = try await store.head()
    try await db.writer.write { db in
        try db.execute(sql: "DROP TRIGGER audit_no_delete")
        try db.execute(sql: "DELETE FROM audit WHERE seq = 4")
    }
    #expect(try await store.verify().isIntact)
    #expect(try await store.head() != kept)
}

@Test func concurrentAppendsKeepOneUnbrokenChain() async throws {
    let store = AuditStore(database: try .inMemory())
    await withTaskGroup(of: Void.self) { group in
        for n in 0..<40 { group.addTask { _ = try? await store.append(entry(n)) } }
    }
    let result = try await store.verify()
    #expect(result.isIntact && result.rows == 40)
}
