import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)

/// A side chat with `count` alternating user and assistant messages, returning their ids in order.
private func chat(_ sessions: SessionManager, messages count: Int) async throws -> (segment: String, ids: [String]) {
    let segment = try await sessions.createSideChat(title: "Trip", now: noon)
    var ids: [String] = []
    for index in 0..<count {
        let role: MessageRole = index.isMultiple(of: 2) ? .user : .assistant
        ids.append(try await sessions.append(role: role, content: [.text("message \(index)")], status: .complete, to: segment, now: noon.addingTimeInterval(Double(index))))
    }
    return (segment, ids)
}

@Test func truncatingFromAMessageRemovesItAndEveryLaterOneAndRefreshesTheSummary() async throws {
    let sessions = SessionManager(database: try .inMemory())
    let (segment, ids) = try await chat(sessions, messages: 5)
    #expect(try await sessions.truncate(inSegment: segment, from: ids[2]) == 3)
    #expect(await sessions.messages(inSegment: segment).map(\.id) == Array(ids[..<2]))
    let summary = try #require(try await sessions.sideChats().first { $0.id == segment })
    #expect(summary.messageCount == 2 && summary.preview == "message 0")
}

@Test func truncatingWithKeepingLeavesTheMessageItself() async throws {
    let sessions = SessionManager(database: try .inMemory())
    let (segment, ids) = try await chat(sessions, messages: 4)
    #expect(try await sessions.truncate(inSegment: segment, from: ids[1], keeping: true) == 2)
    #expect(await sessions.messages(inSegment: segment).map(\.id) == Array(ids[..<2]))
}

@Test func truncatingKeepingTheLastMessageRemovesNothing() async throws {
    let sessions = SessionManager(database: try .inMemory())
    let (segment, ids) = try await chat(sessions, messages: 3)
    #expect(try await sessions.truncate(inSegment: segment, from: ids[2], keeping: true) == 0)
    #expect(await sessions.messages(inSegment: segment).count == 3)
}

@Test func truncatingFromTheFirstMessageEmptiesTheChat() async throws {
    let sessions = SessionManager(database: try .inMemory())
    let (segment, ids) = try await chat(sessions, messages: 3)
    #expect(try await sessions.truncate(inSegment: segment, from: ids[0]) == 3)
    #expect(await sessions.messages(inSegment: segment).isEmpty)
    #expect(try await sessions.sideChats().first { $0.id == segment }?.messageCount == 0)
}

@Test func aMessageThatIsGoneOrBelongsToAnotherChatCannotBeTruncatedFrom() async throws {
    let sessions = SessionManager(database: try .inMemory())
    let (segment, _) = try await chat(sessions, messages: 2)
    let (_, others) = try await chat(sessions, messages: 2)
    await #expect(throws: ChatError.self) { try await sessions.truncate(inSegment: segment, from: "no-such-message") }
    await #expect(throws: ChatError.self) { try await sessions.truncate(inSegment: segment, from: others[0]) }
    #expect(await sessions.messages(inSegment: segment).count == 2)
}

@Test func aSavedFoldThatReachesIntoTheRemovedPartIsClearedAndAnEarlierOneIsKept() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let (segment, ids) = try await chat(sessions, messages: 5)
    func fold() async throws -> String? { try await database.reader.read { try String.fetchOne($0, sql: "SELECT fold_json FROM segment WHERE id = ?", arguments: [segment]) } }
    func setFold(boundary: Int) async throws {
        try await database.writer.write { try $0.execute(sql: "UPDATE segment SET fold_json = ? WHERE id = ?", arguments: ["{\"boundary\":\(boundary)}", segment]) }
    }
    try await setFold(boundary: 1)
    _ = try await sessions.truncate(inSegment: segment, from: ids[3])
    #expect(try await fold() != nil, "a fold that ends before the cut still describes what is left")
    try await setFold(boundary: 3)
    _ = try await sessions.truncate(inSegment: segment, from: ids[2])
    #expect(try await fold() == nil, "the model must never read a summary of what was removed")
}

@Test func truncatingEmitsTheDeleteOfEveryRemovedMessageForSync() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let (segment, ids) = try await chat(sessions, messages: 3)
    let before = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_outbox WHERE record_type = 'Message' AND op = 'delete'") } ?? -1
    _ = try await sessions.truncate(inSegment: segment, from: ids[1])
    let after = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_outbox WHERE record_type = 'Message' AND op = 'delete'") } ?? -1
    #expect(after - before == 2)
}

@Test func pinningASideChatKeepsItFirstAndUnpinningReturnsItToActivityOrder() async throws {
    let sessions = SessionManager(database: try .inMemory())
    let older = try await sessions.createSideChat(title: "Older", now: noon)
    let newer = try await sessions.createSideChat(title: "Newer", now: noon.addingTimeInterval(60))
    #expect(try await sessions.sideChats().map(\.id) == [newer, older])
    try await sessions.setPinned(true, for: older)
    let pinned = try await sessions.sideChats()
    #expect(pinned.map(\.id) == [older, newer] && pinned.first?.pinned == true && pinned.last?.pinned == false)
    try await sessions.setPinned(false, for: older)
    #expect(try await sessions.sideChats().map(\.id) == [newer, older])
}

@Test func pinningOnlyAppliesToSideChatsAndAnUnknownIdChangesNothing() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let day = try await sessions.startConversation(source: "notch", now: noon)
    try await sessions.setPinned(true, for: day)
    try await sessions.setPinned(true, for: "no-such-chat")
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM segment WHERE pinned = 1") } == 0)
}

@Test func aPinChangeQueuesTheSegmentForSync() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let id = try await sessions.createSideChat(title: "Pin me", now: noon)
    try await database.writer.write { try $0.execute(sql: "DELETE FROM sync_outbox") }
    try await sessions.setPinned(true, for: id)
    let queued = try await database.reader.read { try String.fetchAll($0, sql: "SELECT record_name FROM sync_outbox WHERE record_type = 'Segment'") }
    #expect(queued.count == 1 && queued[0].contains(id))
}
