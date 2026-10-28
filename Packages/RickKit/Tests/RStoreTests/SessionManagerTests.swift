import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func assistantRow(_ sessions: SessionManager) async throws -> String {
    _ = try await sessions.beginUserTurn()
    return try await sessions.append(role: .assistant, content: [], status: .streaming)
}

private func partialReply() -> Reply {
    var reply = Reply()
    reply.apply(snapshot: "Half an ans")
    reply.apply(.started(id: "s", name: "call_mcp_tool", argument: "files/read"))
    return reply
}

@Test func incrementalSaveSurvivesACrashAndRecoveryKeepsThePartialReply() async throws {
    let database = try RickDatabase.inMemory()
    let id = try await assistantRow(SessionManager(database: database))
    let first = SessionManager(database: database)
    try await first.updateStatus(messageID: id, status: .streaming, content: partialReply().blocks)

    // A new manager stands in for the relaunched process.
    let relaunched = SessionManager(database: database)
    try await relaunched.recoverOrphanedSegments()
    let stored = try #require(await relaunched.messages(inSegment: await segmentID(database)).first)
    #expect(stored.status == .interrupted)
    #expect(stored.reply.end == .interrupted)
    #expect(stored.reply.text == "Half an ans")
    guard case .tool(let step) = stored.reply.parts.last else { Issue.record("Expected the open step"); return }
    #expect(step.status == .failed && step.result == "Interrupted")
    #expect(stored.transcriptMessage?.plainText == "Half an ans")
}

private func segmentID(_ database: RickDatabase) async throws -> String {
    try await database.reader.read { try String.fetchOne($0, sql: "SELECT id FROM segment") ?? "" }
}

@Test func errorAndLengthLimitStatesPersistWithTheirPartialText() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let failedID = try await assistantRow(sessions)
    var failed = partialReply()
    failed.finish(.failed("Connection lost"))
    try await sessions.updateStatus(messageID: failedID, status: MessageRecord.Status(failed.end), content: failed.blocks)
    let cutOffID = try await sessions.append(role: .assistant, content: [], status: .streaming)
    var cutOff = Reply(text: "Long answer")
    cutOff.finish(.cutOff)
    try await sessions.updateStatus(messageID: cutOffID, status: MessageRecord.Status(cutOff.end), content: cutOff.blocks)

    let rows = await sessions.messages(inSegment: try await segmentID(database))
    #expect(rows[0].reply.end == .failed("Connection lost"))
    #expect(rows[0].reply.text == "Half an ans")
    #expect(rows[0].transcriptMessage == nil)
    #expect(rows[1].reply.end == .cutOff)
    #expect(rows[1].reply.text == "Long answer")
    #expect(rows[1].transcriptMessage?.plainText == "Long answer")
}

@Test func persistedPartsRestoreInOrderAndOldRowsStillDecode() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    _ = try await sessions.beginUserTurn()
    var reply = Reply()
    reply.apply(snapshot: "Before")
    reply.apply(.started(id: "s", name: "read_skill", argument: "a/SKILL.md"))
    reply.apply(.finished(id: "s", status: .done, result: "9 characters", duration: 0.4))
    reply.apply(snapshot: "Before after")
    reply.finish(.complete)
    let id = try await sessions.append(role: .assistant, content: reply.blocks, status: .complete)
    let legacyID = try await sessions.append(role: .assistant, content: [], status: .complete)
    let failedLegacyID = try await sessions.append(role: .assistant, content: [], status: .complete)
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE message SET content_json = ? WHERE id = ?", arguments: [#"[{"text":{"_0":"plain old reply"}}]"#, legacyID])
        try db.execute(sql: "UPDATE message SET content_json = ?, status = 'error' WHERE id = ?", arguments: [#"[{"text":{"_0":"old failure"}}]"#, failedLegacyID])
    }
    let rows = await sessions.messages(inSegment: try await segmentID(database))
    #expect(rows.first { $0.id == id }?.reply.parts == reply.parts)
    #expect(rows.first { $0.id == id }?.reply.end == .complete)
    #expect(rows.first { $0.id == legacyID }?.reply.text == "plain old reply")
    let failed = try #require(rows.first { $0.id == failedLegacyID })
    #expect(failed.reply.end == .failed("old failure"))
    #expect(failed.reply.parts.isEmpty)
}

@Test func stoppedRepliesJoinTheTranscriptOnlyWhenTheyHaveText() {
    let partial = transcriptMessage(role: .assistant, content: Reply(text: "Partial").blocks, status: .aborted)
    #expect(partial?.plainText == "Partial")
    #expect(transcriptMessage(role: .assistant, content: [], status: .aborted) == nil)
    var onlySteps = Reply()
    onlySteps.apply(.started(id: "s", name: "tool", argument: ""))
    onlySteps.finish(.stopped)
    #expect(transcriptMessage(role: .assistant, content: onlySteps.blocks, status: .aborted) == nil)
    #expect(transcriptMessage(role: .assistant, content: Reply(text: "Cut").blocks, status: .truncated)?.plainText == "Cut")
    #expect(transcriptMessage(role: .assistant, content: Reply(text: "Bad").blocks, status: .error) == nil)
    #expect(transcriptMessage(role: .user, content: [.text("Hi")], status: .complete)?.plainText == "Hi")
}
