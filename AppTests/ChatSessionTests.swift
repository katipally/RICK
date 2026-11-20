@testable import Rick
import Foundation
import GRDB
import RChat
import RHome
import RModels
import RStore
import XCTest

@MainActor
final class ChatSessionTests: XCTestCase {
    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-chat-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    func testContinueReplacesVisibleSessionAndNewChatClearsDraftAndRetry() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("First session only")], status: .complete)
        try await chat.sessions.append(role: .assistant, content: [.text("First reply")], status: .complete)
        try await chat.sessions.closeCurrentSegment()
        let second = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("Unrelated second session")], status: .complete)

        chat.continueConversation(segmentID: second)
        await chat.finishPendingResponse()
        chat.input = "Draft from the second session"
        chat.addAttachment(Attachment(filename: "old.txt", text: "Old attachment"))
        chat.contextNotice = "Old notice"
        chat.continueConversation(segmentID: first)
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.activeSegmentID, first)
        XCTAssertEqual(chat.messages.map(\.text), ["First session only", "First reply"])
        XCTAssertTrue(chat.input.isEmpty)
        XCTAssertTrue(chat.attachments.isEmpty)
        XCTAssertNil(chat.contextNotice)
        XCTAssertTrue(chat.canRetry)

        chat.input = "Another unsent draft"
        chat.addAttachment(Attachment(filename: "new.txt", text: "Unsent attachment"))
        chat.errorText = "Old error"
        chat.newSession()
        await chat.finishPendingResponse()
        XCTAssertTrue(chat.input.isEmpty)
        XCTAssertTrue(chat.attachments.isEmpty)
        XCTAssertNil(chat.errorText)
        XCTAssertNil(chat.activeSegmentID)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(chat.canRetry)
        XCTAssertEqual(chat.phase, .idle)
        // Historical chats survive; a new chat only clears the live state.
        let oldRows = await chat.sessions.messages(inSegment: first)
        XCTAssertEqual(oldRows.count, 2)
    }

    func testATaskResultFromAPastDayChatLandsInTodaysChatWithAFromLabel() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let past = try await chat.sessions.beginUserTurn(now: .now - 3 * 86_400).segmentID
        let step = ToolStep(id: ToolStep.reportPrefix + "t1:done", name: "Task done", argument: "Tidy", status: .done, result: "ok")
        chat.keepNote(step, for: TaskRecord(origin: TaskRecord.backgroundOrigin, goal: "Tidy", conversation: past))
        await chat.lastNote?.value
        let home = try await chat.sessions.resultHome(origin: past)
        XCTAssertNotEqual(home.segmentID, past)
        let kept = await chat.sessions.messages(inSegment: home.segmentID)
        guard case .tool(let note)? = kept.first?.content.first else { return XCTFail("The note is missing") }
        let label = try XCTUnwrap(home.fromDay.flatMap(SessionManager.dayLabel))
        XCTAssertEqual(note.argument, "Tidy (from \(label))")
        let stayed = await chat.sessions.messages(inSegment: past)
        XCTAssertTrue(stayed.isEmpty)
    }

    func testAMessageQueuedWhileNothingRunsIsRefusedAndLeavesNoQueue() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(chat.queue("Also check the second folder"))
        chat.withdrawQueued(1)
        XCTAssertTrue(chat.queued.isEmpty)
        XCTAssertEqual(chat.phase, .idle)
    }

    func testASpokenStopWhileIdleStartsNothingAndLeavesTheDraftAlone() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.input = "half typed"
        XCTAssertTrue(chat.sendDictation("Stop."))
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertEqual(chat.runID, 0)
        XCTAssertEqual(chat.input, "half typed")
    }

    func testADraftWithMentionsStaysInTheComposerWhenNothingIsRunningToTakeIt() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.draft = [.text("use "), .mention(Mention(kind: .skill, name: "review", text: "$review")), .text(" now")]
        chat.queueDraft()
        XCTAssertEqual(chat.draft.count, 3)
        XCTAssertTrue(chat.queued.isEmpty)
    }

    func testADraftWithAnAttachmentIsKeptAndExplainedInsteadOfJoiningARunningReply() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.draft = [.text("see "), .attachment(Attachment(filename: "notes.txt", text: "Notes"))]
        chat.queueDraft()
        XCTAssertEqual(chat.draft.count, 2)
        XCTAssertNotNil(chat.errorText)
        XCTAssertTrue(chat.queued.isEmpty)
    }

    func testRefreshingModelStatusRereadsTheSystemModelOnlyWhenAvailabilityChanges() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.core.refreshModelStatus()
        let (status, name, size, images) = (chat.core.modelStatus, chat.core.modelName, chat.core.contextSize, chat.core.supportsImages)
        let clock = ContinuousClock()
        let repeated = clock.measure { for _ in 0..<10 { chat.core.refreshModelStatus() } }
        XCTAssertEqual(chat.core.modelStatus, status)
        XCTAssertEqual(chat.core.modelName, name)
        XCTAssertEqual(chat.core.contextSize, size)
        XCTAssertEqual(chat.core.supportsImages, images)
        XCTAssertLessThan(repeated, .milliseconds(100), "Ten refreshes should not re-read the system model's name and context size, which takes about 13 ms each.")
    }

    func testFailedContinueKeepsCurrentMessagesAndDraft() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("Keep me")], status: .complete)
        chat.continueConversation(segmentID: current)
        await chat.finishPendingResponse()
        chat.input = "Unsaved draft"
        chat.continueConversation(segmentID: "deleted")
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.activeSegmentID, current)
        XCTAssertEqual(chat.messages.map(\.text), ["Keep me"])
        XCTAssertEqual(chat.input, "Unsaved draft")
        XCTAssertNotNil(chat.errorText)
        XCTAssertEqual(chat.phase, .idle)
    }

    func testHistoryFeedCannotPageIntoAnotherConversation() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await chat.sessions.beginUserTurn().segmentID
        for index in 0..<35 {
            try await chat.sessions.append(role: .user, content: [.text("First \(index)")], status: .complete)
        }
        try await chat.sessions.closeCurrentSegment()
        let second = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("Second only")], status: .complete)
        let feed = HistoryFeed(sessions: chat.sessions)
        await feed.reset(.segment(first))
        XCTAssertEqual(feed.items.count, 30)
        XCTAssertTrue(feed.hasOlder)
        feed.requestOlder(beforeInsert: {})
        let deadline = ContinuousClock.now + .seconds(3)
        while feed.hasOlder && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(feed.items.count, 35)
        XCTAssertTrue(feed.items.allSatisfy { $0.segmentID == first })
        XCTAssertFalse(feed.hasOlder)
        await feed.reset(.segment(second))
        XCTAssertEqual(feed.items.map(\.message.text), ["Second only"])
        XCTAssertFalse(feed.hasOlder)
    }

    func testASendThatFailsBeforeItIsSavedKeepsTheDraftAndShowsAFailureWithoutRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-unsent-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        try chat.core.setModel(.apple)
        try XCTSkipUnless(chat.core.canChat, "A model is needed for the send to start.")
        try await database.writer.write { try $0.execute(sql: "DROP TABLE message; DROP TABLE segment") }
        chat.input = "Needs a saved turn"
        chat.send()
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.input, "Needs a saved turn", "the text is back in the composer")
        XCTAssertTrue(chat.showsFailure, "a closed notch still has something to show")
        XCTAssertFalse(chat.canRetry, "retrying would send an older message")
        chat.dismissFailure()
        XCTAssertFalse(chat.showsFailure)
        XCTAssertEqual(chat.input, "Needs a saved turn", "Dismiss leaves the draft for the composer")
    }

    func testADictationThatFailsBeforeItIsSavedPutsTheWordsBackBehindTheDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-unsent-voice-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        try chat.core.setModel(.apple)
        try XCTSkipUnless(chat.core.canChat, "A model is needed for the send to start.")
        try await database.writer.write { try $0.execute(sql: "DROP TABLE message; DROP TABLE segment") }
        chat.input = "Typed so far"
        XCTAssertTrue(chat.sendDictation("and spoken"))
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.input, "Typed so far and spoken")
        XCTAssertTrue(chat.showsFailure)
        XCTAssertFalse(chat.canRetry)
    }

    private struct Running: TaskDelegating {
        var running: Set<TaskID>
        func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "x", title: "", status: .running) }
        func list() async -> [BackgroundSummary] { [] }
        func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
        func steer(_ id: TaskID, _ text: String) async throws {}
        func stop(_ id: TaskID) async throws {}
    }

    func testAChatStopLeavesABackgroundTasksApprovalPendingAndDeniesTheChatsOwn() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.core.delegate = Running(running: ["bg1"])
        let approvals = chat.core.approvals
        func request(_ tool: String, task: TaskID, parent: TaskID? = nil) -> ApprovalRequest { ApprovalRequest(tool: tool, action: "send", summary: "Send it", risk: .externalEffect, taskID: task, parentTaskID: parent) }
        let chatAsk = Task { await approvals.present(request("chat-mail", task: "chat1")) }
        let background = Task { await approvals.present(request("bg-mail", task: "bg1")) }
        let child = Task { await approvals.present(request("child-mail", task: "sub1", parent: "bg1")) }
        for _ in 0..<500 where approvals.queue.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(approvals.queue.count, 3)

        chat.interrupt()
        let denied = await chatAsk.value
        XCTAssertEqual(denied, .deny)
        XCTAssertEqual(approvals.queue.map(\.request.tool), ["bg-mail", "child-mail"])

        approvals.cancelAll()
        let rest = [await background.value, await child.value]
        XCTAssertEqual(rest, [.deny, .deny], "app quit denies everything")
    }

    func testInterruptCallsOnInterruptBeforeItReturnsSoSpeechStopsAtOnce() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        var calls = 0
        chat.onInterrupt = { calls += 1 }
        chat.interrupt()
        XCTAssertEqual(calls, 1)
        chat.interrupt()
        XCTAssertEqual(calls, 2, "every stop, even with nothing running")
    }
}
