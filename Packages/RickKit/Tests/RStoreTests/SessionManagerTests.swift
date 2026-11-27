import Foundation
import GRDB
import RChat
import RHome
import Testing
@testable import RStore
import RTestSupport

private func assistantRow(_ sessions: SessionManager) async throws -> String {
    _ = try await sessions.beginUserTurn()
    return try await sessions.append(role: .assistant, content: [], status: .streaming)
}

private func partialReply() -> Reply {
    var reply = Reply()
    reply.apply(snapshot: "Half an ans")
    reply.apply(.started(id: "s", name: "mcp_files_read_file", argument: "files/read"))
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
    #expect(step.status == .cancelled && step.result == "Interrupted")
    #expect(stored.transcriptMessage?.plainText == "Half an ans" + cutOffMark)
}

private func segmentID(_ database: RickDatabase) async throws -> String {
    try await database.reader.read { try String.fetchOne($0, sql: "SELECT id FROM segment") ?? "" }
}

@Test func aReplyThatHitItsTurnLimitPersistsAsLimitedAndStaysInTheTranscript() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let id = try await assistantRow(sessions)
    var limited = Reply(text: "Did two of three.")
    limited.finish(.limited)
    #expect(MessageRecord.Status(limited.end) == .limited)
    try await sessions.updateStatus(messageID: id, status: MessageRecord.Status(limited.end), content: limited.blocks)

    let rows = await sessions.messages(inSegment: try await segmentID(database))
    #expect(rows[0].reply.end == .limited)
    #expect(rows[0].reply.text == "Did two of three.")
    #expect(rows[0].transcriptMessage?.plainText == "Did two of three.")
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

@Test func aReplyThatCouldNotStartKeepsItsReasonAfterReload() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    _ = try await sessions.beginUserTurn()
    var reply = Reply()
    reply.finish(.unavailable("No model selected. Pick one to start."))
    let id = try await sessions.append(role: .assistant, content: reply.blocks, status: MessageRecord.Status(reply.end))
    let emptyOldID = try await sessions.append(role: .assistant, content: [], status: .error)
    let rows = await sessions.messages(inSegment: try await segmentID(database))
    let reloaded = try #require(rows.first { $0.id == id })
    #expect(reloaded.status == .error)
    #expect(reloaded.reply.end == .failed("No model selected. Pick one to start."))
    #expect(rows.first { $0.id == emptyOldID }?.reply.end == .failed("The previous reply failed. Try again or start a new conversation."))
}

@Test func aReplyThatCouldNotStartIsNotShownToTheModelAsAnswerText() {
    var reply = Reply()
    reply.finish(.unavailable("No model selected. Pick one to start."))
    #expect(reply.blocks == [.failure("No model selected. Pick one to start.")])
    #expect(transcriptMessage(role: .assistant, content: reply.blocks, status: MessageRecord.Status(reply.end)) == nil)
    #expect(transcriptMessage(role: .assistant, content: [.text("partial"), .failure("No model selected.")], status: .complete)?.plainText == "partial")
}

@Test func repliesKeepTheirToolStepsAndDropThinkingForTheModel() {
    var reply = Reply()
    reply.apply(thinking: "private")
    reply.apply(snapshot: "Looking.")
    reply.apply(.started(id: "s1", name: "files", argument: "read notes.txt"))
    reply.apply(.finished(id: "s1", status: .done, result: "42 lines", duration: 0.1))
    reply.apply(snapshot: "Looking.Done.")
    reply.finish(.complete)
    let message = transcriptMessage(role: .assistant, content: reply.blocks, status: .complete)
    #expect(message?.content == [.text("Looking."), .tool(ToolStep(id: "s1", name: "files", argument: "read notes.txt", status: .done, result: "42 lines", duration: 0.1)), .text("Done.")])
}

@Test func stoppedRepliesJoinTheTranscriptWhenTheyHaveTextOrToolSteps() {
    let partial = transcriptMessage(role: .assistant, content: Reply(text: "Partial").blocks, status: .aborted)
    #expect(partial?.plainText == "Partial" + cutOffMark)
    #expect(transcriptMessage(role: .assistant, content: [], status: .aborted) == nil)
    var onlySteps = Reply()
    onlySteps.apply(.started(id: "s", name: "tool", argument: ""))
    onlySteps.finish(.stopped)
    #expect(transcriptMessage(role: .assistant, content: onlySteps.blocks, status: .aborted)?.content == onlySteps.blocks + [.text(cutOffMark)])
    #expect(transcriptMessage(role: .assistant, content: Reply(text: "Cut").blocks, status: .truncated)?.plainText == "Cut")
    #expect(transcriptMessage(role: .assistant, content: Reply(text: "Bad").blocks, status: .error) == nil)
    #expect(transcriptMessage(role: .user, content: [.text("Hi")], status: .complete)?.plainText == "Hi")
}

@Test func continuedConversationLoadsOnlyItsActiveContextAndReceivesFutureTurns() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let first = try await sessions.beginUserTurn().segmentID
    try await sessions.append(role: .user, content: [.text("First chat question")], status: .complete)
    let replaced = try await sessions.append(role: .assistant, content: [.text("Obsolete answer")], status: .complete)
    try await sessions.deactivateMessage(replaced)
    try await sessions.append(role: .assistant, content: [.text("First chat answer")], status: .complete)
    try await sessions.closeCurrentSegment()
    let second = try await sessions.createSideChat(title: "")
    try await sessions.append(role: .user, content: [.text("Private second chat")], status: .complete, to: second)

    let stored = try await sessions.resumeConversation(first)
    let context = await sessions.modelTranscript(from: stored)
    #expect(context.map(\.plainText) == ["First chat question", "First chat answer"])
    let turn = try await sessions.beginUserTurn()
    #expect(turn.segmentID == first && !turn.startedNewSegment)
    try await sessions.append(role: .user, content: [.text("Follow-up in first chat")], status: .complete)
    #expect(await sessions.messages(inSegment: first).last?.transcriptMessage?.plainText == "Follow-up in first chat")
    #expect(await sessions.messages(inSegment: second).count == 1)
}

@Test func failedContinuationDoesNotCloseOrReplaceTheLiveConversation() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let active = try await sessions.beginUserTurn().segmentID
    try await sessions.append(role: .user, content: [.text("Keep this context")], status: .complete)
    do {
        _ = try await sessions.resumeConversation("deleted-conversation")
        Issue.record("A missing conversation should fail")
    } catch {}
    let endedAt = try await database.reader.read { try Segment.fetchOne($0, key: active)?.endedAt }
    #expect(endedAt == nil)
    let next = try await sessions.beginUserTurn()
    #expect(next.segmentID == active && !next.startedNewSegment)
    try await sessions.append(role: .user, content: [.text("Still in the same chat")], status: .complete)
    #expect(await sessions.messages(inSegment: active).count == 2)
}

@Test func theMainThreadContinuesAcrossTimeAndClosing() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let now = Date()
    let first = try await sessions.beginUserTurn(now: now).segmentID
    try await sessions.append(role: .user, content: [.text("Old context")], status: .complete, now: now)
    let later = try await sessions.beginUserTurn(now: now + 86_400)
    #expect(later.segmentID == first && !later.startedNewSegment)
    try await sessions.closeCurrentSegment(now: now + 62)
    let reopened = try await sessions.beginUserTurn(now: now + 63)
    #expect(reopened.segmentID == first && !reopened.startedNewSegment)
    #expect(await sessions.messages(inSegment: first).count == 1)
}

@Test func aRowRecordsWhatAnsweredOnceItIsKnownAndKeepsItThroughLaterSaves() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let id = try await assistantRow(sessions)
    func row() async throws -> MessageRecord { try #require(try await database.writer.read { try MessageRecord.fetchOne($0, key: id) }) }
    let before = try await row()
    #expect(before.model == nil && before.provider == nil)
    try await sessions.updateStatus(messageID: id, status: .streaming, model: "claude-fable-5-1", provider: "anthropic")
    try await sessions.updateStatus(messageID: id, status: .complete, content: partialReply().blocks)
    let after = try await row()
    #expect(after.model == "claude-fable-5-1" && after.provider == "anthropic" && after.status == MessageRecord.Status.complete.rawValue)
}

@Test func aStoredReplyCarriesTheProviderThatAnsweredIt() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let segment = try await sessions.beginUserTurn().segmentID
    let id = try await sessions.append(role: .assistant, content: [], status: .streaming, model: "apple", provider: "apple-local")
    let old = try await sessions.append(role: .assistant, content: [], status: .complete)
    let stored = await sessions.messages(inSegment: segment)
    #expect(stored.first { $0.id == id }?.reply.ranOn == "On device")
    #expect(stored.first { $0.id == old }?.reply.ranOn == nil, "a row saved before the provider was recorded shows nothing")
}

@MainActor @Test func anAgentHasOneThreadKeyedByItsIdThatFollowsRenameAndOutlivesDeletion() async throws {
    let home = RickHome(root: TestScratch.url("rick-agent-thread-\(UUID().uuidString)"))
    try home.prepare()
    let file = AgentProfiles.open(home: home)
    try AgentProfiles.update(file) { try _ = AgentProfiles.add(&$0, name: "Scout", baseRoleID: "researcher", prompt: "", toolAllowlist: [], home: home) }
    let sessions = SessionManager(database: try RickDatabase.inMemory())

    let thread = try await sessions.agentThread(id: "scout")
    #expect(try await sessions.agentThread(id: "scout") == thread)
    #expect(try await sessions.agentThread(id: "other") != thread)
    #expect(try await sessions.sideChats().first { $0.id == thread }?.title == "Scout")

    try AgentProfiles.update(file) { try AgentProfiles.rename(&$0, "scout", to: "Finder") }
    #expect(try await sessions.agentThread(id: "scout") == thread)
    #expect(try await sessions.sideChats().first { $0.id == thread }?.title == "Finder")

    try AgentProfiles.update(file) { try _ = AgentProfiles.remove(&$0, "scout") }
    #expect(try await sessions.sideChats().first { $0.id == thread }?.title?.contains("scout") == false)
    #expect(try await sessions.sideChats().first { $0.id == thread }?.title?.contains("deleted") == true)
}

@Test func aMessageRowThatCannotBeDecodedIsSkippedAndTheConversationStillOpens() async throws {
    let database = try RickDatabase.inMemory()
    let manager = SessionManager(database: database)
    let segment = try await manager.createSideChat(title: "Damaged", brief: "first")
    try await manager.append(role: .assistant, content: [.text("kept reply")], status: .complete, to: segment)
    let damaged = try await manager.append(role: .assistant, content: [.text("lost reply")], status: .complete, to: segment)
    try await manager.append(role: .user, content: [.text("last")], status: .complete, to: segment)
    try await database.writer.write { try $0.execute(sql: "UPDATE message SET created_at = 'yesterday' WHERE id = ?", arguments: [damaged]) }
    let opened = try await manager.resumeConversation(segment)
    #expect(opened.map(\.id).contains(damaged) == false && opened.count == 3)
    #expect(await manager.messages(inSegment: segment).count == 3)
    #expect(try await manager.excerpt(inSegment: segment, around: 1, radius: 3)?.messages.count == 3)
}
