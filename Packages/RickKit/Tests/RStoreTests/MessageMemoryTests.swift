import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func reply(_ sessions: SessionManager) async throws -> (segment: String, reply: String) {
    let turn = try await sessions.beginUserTurn()
    try await sessions.append(role: .user, content: [.text("Who is Pixel?")], status: .complete)
    return (turn.segmentID, try await sessions.append(role: .assistant, content: [.text("Pixel says hi.")], status: .complete))
}

private let used = [
    SessionManager.MemoryUsed(factID: "b", text: "The user drinks green tea.", recalled: true),
    SessionManager.MemoryUsed(factID: "a", text: "The user's cat is named Pixel.", recalled: false)
]

@Test func memoryMigrationAddsTheTableWithItsCascade() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue, upTo: "v17_audit_retention")
    #expect(try !queue.read { try $0.tableExists("message_memory") })
    try RickDatabase.migrator(keepsSettingTable: false).migrate(queue)
    try queue.read { db in
        #expect(try db.columns(in: "message_memory").map(\.name) == ["message_id", "fact_id", "text", "recalled"])
        let key = try #require(try db.foreignKeys(on: "message_memory").first)
        #expect(key.destinationTable == "message")
    }
}

@Test func theFactsAReplyUsedRoundTripInOrderAndSurviveReload() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let (segment, id) = try await reply(sessions)
    try await sessions.recordMemory(used, for: [id])

    let page = try await sessions.page(inSegment: segment, limit: 10)
    let stored = try #require(page.rows.last?.message)
    #expect(stored.memory == used)
    #expect(await sessions.messages(inSegment: segment).last?.memory == used)
    #expect(try await sessions.resumeConversation(segment).last?.memory == used)
    #expect(try await sessions.earlierMessages(excluding: nil).rows.last?.message.memory == used)
    #expect(page.rows.first?.message.memory.isEmpty == true)
}

@Test func recordingAgainReplaces() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let (segment, id) = try await reply(sessions)
    try await sessions.recordMemory(used, for: [id])
    let edited = [SessionManager.MemoryUsed(factID: "a", text: "The user's cat is called Pixel.", recalled: false)]
    try await sessions.recordMemory(edited, for: [id])
    #expect(await sessions.messages(inSegment: segment).last?.memory == edited)
}

@Test func recordingNothingClearsWhatWasThere() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let (segment, id) = try await reply(sessions)
    try await sessions.recordMemory(used, for: [id])
    try await sessions.recordMemory([], for: [id])
    #expect(await sessions.messages(inSegment: segment).last?.memory.isEmpty == true)
}

@Test func deletingAConversationOrMessageRemovesItsMemoryRows() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let (segment, id) = try await reply(sessions)
    try await sessions.recordMemory(used, for: [id])
    let count = { try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message_memory")! } }
    #expect(try await count() == 2)

    try await database.writer.write { try $0.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [id]) }
    #expect(try await count() == 0)

    let again = try await sessions.append(role: .assistant, content: [.text("Again.")], status: .complete)
    try await sessions.recordMemory(used, for: [again])
    #expect(try await count() == 2)
    try await sessions.deleteSegment(segment)
    #expect(try await count() == 0)
}

@Test func scrubbingAFactBlanksItsTextInEveryReplyAndLeavesOthersAlone() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let (segment, first) = try await reply(sessions)
    let second = try await sessions.append(role: .assistant, content: [.text("Again.")], status: .complete)
    try await sessions.recordMemory(used, for: [first, second])

    try await sessions.scrubMemory(factID: "a")
    let replies = await sessions.messages(inSegment: segment).filter { $0.role == .assistant }.map(\.memory)
    let scrubbed = [SessionManager.MemoryUsed(factID: "b", text: "The user drinks green tea.", recalled: true), SessionManager.MemoryUsed(factID: "a", text: "", recalled: false)]
    #expect(replies == [scrubbed, scrubbed])

    try await sessions.scrubMemory(factID: "a")
    try await sessions.scrubMemory(factID: "unknown")
    #expect(await sessions.messages(inSegment: segment).last?.memory == scrubbed, "scrubbing again, or an unknown fact, changes nothing")
}

@Test func aScrubbedNoteStaysScrubbedWhenAnotherReplyRecordsTheFactLater() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let (segment, first) = try await reply(sessions)
    try await sessions.recordMemory(used, for: [first])
    try await sessions.scrubMemory(factID: "b")
    let later = try await sessions.append(role: .assistant, content: [.text("Later.")], status: .complete)
    try await sessions.recordMemory(used, for: [later])
    let memory = await sessions.messages(inSegment: segment).filter { $0.role == .assistant }.map { $0.memory.first { $0.factID == "b" }?.text }
    #expect(memory == ["", "The user drinks green tea."], "only the replies recorded before the scrub lose the text")
}

@Test func theFactsAReplyUsedAreSavedEvenWhenTheStopCancelledTheTask() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let (segment, id) = try await reply(sessions)
    let work = Task {
        while !Task.isCancelled { await Task.yield() }
        try await sessions.recordMemory(used, for: [id])
    }
    work.cancel()
    try await work.value
    #expect(await sessions.messages(inSegment: segment).last?.memory == used)
}
