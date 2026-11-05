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

private func aged(_ n: Int, daysAgo: Double) -> AuditEntry {
    var made = entry(n)
    made.at = Date.now.addingTimeInterval(-daysAgo * 86_400)
    return made
}

private func retention(days: Double = 90, rows: Int = 100_000) -> AuditRetention {
    var policy = AuditRetention()
    policy.maxAge = days * 86_400; policy.keepRows = rows
    return policy
}

@Test func retentionDropsOldRowsAndTheChainStillVerifiesFromTheCheckpoint() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(days: 90))
    for (n, days) in [(1, 200.0), (2, 150), (3, 100), (4, 10), (5, 1)] { try await store.append(aged(n, daysAgo: days)) }
    #expect(try await store.enforceRetention() == 3)
    #expect(try await store.recent().map(\.entry.summary) == ["Send 5", "Send 4"])
    let result = try await store.verify()
    #expect(result.isIntact && result.rows == 2)
    #expect(try await store.enforceRetention() == 0)
    try await store.append(aged(6, daysAgo: 0))
    #expect(try await store.verify().isIntact)
}

@Test func retentionCapsTheRowCountAndKeepsTheNewest() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 3))
    for n in 1...8 { try await store.append(aged(n, daysAgo: 0)) }
    #expect(try await store.enforceRetention() == 5)
    #expect(try await store.recent().map(\.entry.summary) == ["Send 8", "Send 7", "Send 6"])
    #expect(try await store.verify().isIntact)
}

@Test func retentionNeverRemovesTheNewestRowEvenWhenEveryRowIsOld() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(days: 1))
    for n in 1...4 { try await store.append(aged(n, daysAgo: 30)) }
    #expect(try await store.enforceRetention() == 3)
    try await store.append(aged(5, daysAgo: 0))
    let result = try await store.verify()
    #expect(result.isIntact && result.rows == 2)
}

@Test func tamperingInTheRangeAboutToBePrunedBlocksThePrune() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 3))
    for n in 1...8 { try await store.append(aged(n, daysAgo: 0)) }
    try await db.writer.write { db in
        try db.execute(sql: "DROP TRIGGER audit_no_update")
        try db.execute(sql: "UPDATE audit SET decision = 'denied' WHERE seq = 2")
    }
    #expect(try await store.enforceRetention() == 0)
    #expect(try await store.recent(limit: 100).count == 8)
    #expect(try await store.verify().brokenAt == 2)
}

@Test func afterRetentionOnlyRowsUpToTheCheckpointCanBeDeleted() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 2))
    for n in 1...5 { try await store.append(aged(n, daysAgo: 0)) }
    try await store.enforceRetention()
    #expect(throws: DatabaseError.self) { try db.writer.write { try $0.execute(sql: "DELETE FROM audit WHERE seq = 5") } }
    #expect(throws: DatabaseError.self) { try db.writer.write { try $0.execute(sql: "DELETE FROM audit_checkpoint") } }
    #expect(throws: DatabaseError.self) { try db.writer.write { try $0.execute(sql: "UPDATE audit_checkpoint SET through = 1") } }
}

@Test func aForgedCheckpointIsRefused() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 2))
    for n in 1...5 { try await store.append(aged(n, daysAgo: 0)) }
    let newest = try await store.head() ?? ""
    func forgery(_ sql: String) throws { try db.writer.write { try $0.execute(sql: sql) } }
    #expect(throws: DatabaseError.self) { try forgery("INSERT INTO audit_checkpoint (id, through, hash) VALUES (1, 3, 'forged')") }
    #expect(throws: DatabaseError.self) { try forgery("INSERT INTO audit_checkpoint (id, through, hash) VALUES (1, 5, '\(newest)')") }
    try await store.enforceRetention()
    #expect(throws: DatabaseError.self) { try forgery("UPDATE audit_checkpoint SET through = 4, hash = 'forged'") }
    #expect(throws: DatabaseError.self) { try forgery("UPDATE audit_checkpoint SET through = 5, hash = '\(newest)'") }
    #expect(try await store.verify().isIntact)
}

@Test func aRowBelowTheCheckpointIsABreak() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 2))
    for n in 1...5 { try await store.append(aged(n, daysAgo: 0)) }
    try await store.enforceRetention()
    try await db.writer.write { db in
        try db.execute(sql: """
            INSERT INTO audit (seq, ts, phase, caller, tool, action, risk, summary, args_digest, decision, decided_by, outward, prev_hash, hash)
            VALUES (1, 0, 'decided', 'chat', 'mail', 'send', 'externalEffect', 's', 'd', 'allowed', 'notch', 0, 'x', 'y')
            """)
    }
    #expect(try await store.verify().brokenAt == 1)
}

@Test func anEditedRowAfterTheCheckpointIsStillFound() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 3))
    for n in 1...6 { try await store.append(aged(n, daysAgo: 0)) }
    try await store.enforceRetention()
    try await db.writer.write { db in
        try db.execute(sql: "DROP TRIGGER audit_no_update")
        try db.execute(sql: "UPDATE audit SET decision = 'denied' WHERE seq = 5")
    }
    #expect(try await store.verify().brokenAt == 5)
}

@Test func appendingPrunesOnItsOwnEveryTwoHundredFiftySixthRow() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db, retention: retention(rows: 10))
    for n in 1...256 { try await store.append(aged(n, daysAgo: 0)) }
    #expect(try await store.recent(limit: 1000).count == 10)
    #expect(try await store.verify().isIntact)
}

@Test func aClosedDatabaseRefusesFurtherAppends() async throws {
    let db = try RickDatabase.inMemory()
    let store = AuditStore(database: db)
    try await store.append(entry(1))
    try await db.close()
    await #expect(throws: (any Error).self) { try await store.append(entry(2)) }
}
