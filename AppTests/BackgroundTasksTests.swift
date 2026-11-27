@testable import Rick
import Foundation
import RChat
import RHome
import RStore
import XCTest

private final class Heard: @unchecked Sendable {
    var notices: [BackgroundNotice] = []
    var steered: [String] = []
    var stopped: [TaskID] = []
    var chatNotes: [ToolStep] = []
}

private struct RecordingDelegate: TaskDelegating {
    let heard: Heard
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "x", title: "", status: .running) }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws { await MainActor.run { heard.steered.append(id + ":" + text) } }
    func stop(_ id: TaskID) async throws { await MainActor.run { heard.stopped.append(id) } }
}

@MainActor
final class BackgroundTasksTests: XCTestCase {
    private var store: TaskStore!
    private var tasks: BackgroundTasks!
    private let heard = Heard()
    private var seq: UInt64 = 0

    override func setUp() async throws {
        store = TaskStore(database: try RickDatabase.inMemory())
        tasks = BackgroundTasks(store: store)
        tasks.delegate = RecordingDelegate(heard: heard)
        tasks.onNotice = { [heard] in heard.notices.append($0) }
    }

    private func envelope(_ id: TaskID, _ event: RickEvent) -> EventEnvelope {
        seq += 1
        return EventEnvelope(seq: seq, taskID: id, turnID: nil, event: event)
    }

    private func begin(_ id: TaskID, goal: String = "Sort the invoices. Then archive them.", origin: String = TaskRecord.backgroundOrigin, conversation: String? = nil) async throws {
        _ = try await store.create(TaskRecord(id: id, origin: origin, goal: goal, conversation: conversation), events: [])
        await tasks.apply(envelope(id, .taskCreated(goal: goal, origin: origin)))
    }

    private func end(_ id: TaskID, _ status: TaskStatus, outcome: TaskOutcome? = nil, report: String = "", progress: String? = nil) async throws {
        _ = try await store.update(id) { record in
            record.status = status; record.outcome = outcome; record.report = report
            if let progress { record.progress = progress }
            return []
        }
    }

    func testACompletedTaskSaysSoOnceAndIsReportedToTheModelOnce() async throws {
        try await begin("bg1")
        XCTAssertEqual(tasks.items.map(\.title), ["Sort the invoices"])
        try await end("bg1", .completed, outcome: .completed, report: "Filed 12 invoices.")
        await tasks.apply(envelope("bg1", .turnEnded(status: .completed, outcome: .completed)))
        await tasks.apply(envelope("bg1", .taskStatus(status: .completed, reason: "completed")))
        XCTAssertEqual(heard.notices.count, 1)
        XCTAssertEqual(heard.notices.first?.kind, .finished(ok: true, summary: "Filed 12 invoices."))
        XCTAssertEqual(heard.notices.first?.title, "Sort the invoices")
        XCTAssertEqual(tasks.unseenFinished, 1)
        XCTAssertEqual(tasks.lastFinishedTitle, "Sort the invoices")
        tasks.markSeen()
        XCTAssertEqual(tasks.unseenFinished, 0)
    }

    func testAReseedTellsATaskThatEndedWhileNobodyListenedAndOnlyOnce() async throws {
        try await begin("gap")
        await tasks.seed()
        try await end("gap", .completed, outcome: .completed, report: "Done while lagging.")
        await tasks.seed(reseed: true)
        XCTAssertEqual(heard.notices.map(\.kind), [.finished(ok: true, summary: "Done while lagging.")])
        await tasks.seed(reseed: true)
        XCTAssertEqual(heard.notices.count, 1)
    }

    func testAFailureAndAStopAreSaidDifferently() async throws {
        try await begin("bad")
        try await end("bad", .failed, outcome: .failed, report: "Could not open the folder.")
        await tasks.apply(envelope("bad", .turnEnded(status: .failed, outcome: .failed)))
        try await begin("stopped")
        try await end("stopped", .cancelled, outcome: .cancelled)
        await tasks.apply(envelope("stopped", .taskStatus(status: .cancelled, reason: "cancelled")))
        XCTAssertEqual(heard.notices.map(\.kind), [.finished(ok: false, summary: "Could not open the folder."), .finished(ok: false, summary: "Stopped")])
        XCTAssertEqual(tasks.unseenFinished, 1, "a task the person stopped is not news")
    }

    func testAQuestionBecomesTheActiveQuestionAndAnAnswerGoesToTheTask() async throws {
        try await begin("bg1")
        try await end("bg1", .needsInput, progress: "Asked: Which folder?")
        await tasks.apply(envelope("bg1", .question(id: "q_1", text: "Which folder?", options: ["Docs", "Desktop"])))
        await tasks.apply(envelope("bg1", .turnEnded(status: .needsInput, outcome: nil)))
        await tasks.apply(envelope("bg1", .taskStatus(status: .needsInput, reason: "question")))
        XCTAssertEqual(heard.notices.map(\.kind), [.question("Which folder?", options: ["Docs", "Desktop"])])
        XCTAssertEqual(tasks.activeQuestion, BackgroundTasks.Question(id: "bg1", title: "Sort the invoices", text: "Which folder?", options: ["Docs", "Desktop"]))
        tasks.answer("bg1", text: "  Docs ")
        tasks.answer("bg1", text: "   ")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard.steered, ["bg1:Docs"])

        try await end("bg1", .running)
        await tasks.apply(envelope("bg1", .taskStatus(status: .running, reason: "resumed")))
        XCTAssertNil(tasks.activeQuestion)
        try await end("bg1", .completed, outcome: .completed, report: "Done.")
        await tasks.apply(envelope("bg1", .turnEnded(status: .completed, outcome: .completed)))
        XCTAssertEqual(heard.notices.count, 2, "a resumed task reports its ending")
    }

    private func ask(_ id: TaskID, _ question: String) async throws {
        try await end(id, .needsInput, progress: "Asked: " + question)
        await tasks.apply(envelope(id, .question(id: "q", text: question, options: [])))
    }

    func testAReplyFromANotificationAnswersOnlyTheQuestionTheTaskStillWaitsOn() async throws {
        try await begin("bg1")
        try await ask("bg1", "Which folder?")
        XCTAssertFalse(tasks.answer("bg1", to: BackgroundTasks.digest("Which folder?"), text: "  "), "an empty reply sends nothing")
        XCTAssertFalse(tasks.answer("bg1", to: BackgroundTasks.digest("Which year?"), text: "Docs"), "the task asks something else now")
        XCTAssertFalse(tasks.answer("other", to: BackgroundTasks.digest("Which folder?"), text: "Docs"))
        XCTAssertTrue(tasks.answer("bg1", to: BackgroundTasks.digest("Which folder?"), text: " Docs "))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard.steered, ["bg1:Docs"])
    }

    func testAReplyToAQuestionThatWasAnsweredOrStoppedFallsBack() async throws {
        try await begin("bg1")
        try await ask("bg1", "Which folder?")
        try await end("bg1", .running)
        await tasks.apply(envelope("bg1", .taskStatus(status: .running, reason: "resumed")))
        XCTAssertFalse(tasks.answer("bg1", to: BackgroundTasks.digest("Which folder?"), text: "Docs"))
        try await ask("bg1", "Which folder?")
        try await end("bg1", .cancelled, outcome: .cancelled)
        await tasks.apply(envelope("bg1", .taskStatus(status: .cancelled, reason: "cancelled")))
        XCTAssertFalse(tasks.answer("bg1", to: BackgroundTasks.digest("Which folder?"), text: "Docs"))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(heard.steered.isEmpty)
    }

    func testOtherTasksAndReplayedEventsAreIgnored() async throws {
        try await begin("chat1", origin: TaskRecord.chatOrigin)
        try await begin("cli1", origin: "cli")
        try await begin("tg1", origin: TaskRecord.telegramOrigin)
        XCTAssertTrue(tasks.items.isEmpty)
        try await begin("bg1")
        try await end("bg1", .completed, outcome: .completed, report: "Done.")
        let stale = EventEnvelope(seq: 1, taskID: "bg1", turnID: nil, event: .turnEnded(status: .completed, outcome: .completed))
        await tasks.apply(stale)
        XCTAssertTrue(heard.notices.isEmpty, "an event at or below the task's seeded sequence is already in its record")
        await tasks.apply(envelope("bg1", .turnEnded(status: .completed, outcome: .completed)))
        XCTAssertEqual(heard.notices.count, 1)
    }

    func testARoutineRunReportsBackLikeABackgroundTaskAndACommandLineRunDoesNot() async throws {
        tasks.onChatNote = { [heard] _, step in heard.chatNotes.append(step) }
        try await begin("r1", goal: "Check the build. Then tell me.", origin: Routine.origin)
        try await begin("cli1", goal: "Tidy Downloads", origin: "cli:ttys001")
        XCTAssertEqual(tasks.items.map(\.id), ["r1"])
        try await end("r1", .completed, outcome: .completed, report: "Build is green.")
        await tasks.apply(envelope("r1", .turnEnded(status: .completed, outcome: .completed)))
        await tasks.apply(envelope("cli1", .turnEnded(status: .completed, outcome: .completed)))
        XCTAssertEqual(heard.notices.map(\.kind), [.finished(ok: true, summary: "Build is green.")])
        XCTAssertEqual(heard.notices.first?.title, "Check the build")
        for _ in 0..<200 where heard.chatNotes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(heard.chatNotes.map(\.result), ["Build is green."])
        XCTAssertTrue(heard.chatNotes.first?.id.contains("r1") == true)
    }

    func testCheckpointsUpdateProgressWithoutTouchingTheStore() async throws {
        try await begin("bg1")
        await tasks.apply(envelope("bg1", .checkpoint(progress: "files finished.")))
        XCTAssertEqual(tasks.items.first?.progress, "files finished.")
        XCTAssertEqual(tasks.items.first?.status, .running)
    }

    func testStopGoesToTheDelegate() async throws {
        tasks.stop("bg1")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard.stopped, ["bg1"])
    }

    func testStopOnARowGoesToTheChatTurnItNamesAndElseToTheDelegate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-stop-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let core = RickCore(database: database, home: home)
        core.delegate = RecordingDelegate(heard: heard)
        var chatStopped: [TaskID] = []
        core.stopChatTurn = { id in guard id == "tg1" else { return false }; chatStopped.append(id); return true }
        try await core.inbox.stop("tg1")
        try await core.inbox.stop("bg1")
        XCTAssertEqual(chatStopped, ["tg1"])
        XCTAssertEqual(heard.stopped, ["bg1"])
        XCTAssertFalse(ChatStore(core: core, sessions: SessionManager(database: database)).stop(turn: "tg1"), "an idle chat has no turn to stop")
    }

    func testTheStripShowsActiveTasksAndRecentlyFinishedOnesOnly() async throws {
        try await begin("live", conversation: "c1")
        try await begin("old", conversation: "c1")
        try await begin("elsewhere", conversation: "c2")
        try await end("old", .completed, outcome: .completed, report: "Done.")
        await tasks.apply(envelope("old", .turnEnded(status: .completed, outcome: .completed)))
        XCTAssertEqual(Set(BackgroundTasksStrip(tasks: tasks, chat: "c1").shown.map(\.id)), ["live", "old"])
        XCTAssertEqual(Set(tasks.shown(in: "c1").map(\.id)), ["live", "old"], "the model answers what the strip shows, with no view built to ask")
        XCTAssertEqual(BackgroundTasksStrip.status(.needsInput), "Asking you")
        XCTAssertEqual(BackgroundTasksStrip.status(.failed, outcome: .limitReached), "Stopped at its limit")
        XCTAssertEqual(BackgroundTasksStrip.status(.failed, outcome: .interrupted), "Failed")
    }

    func testTheStripCapsRowsAndCountsTheRest() async throws {
        for index in 1...5 { try await begin("t\(index)", conversation: "c1") }
        let strip = BackgroundTasksStrip(tasks: tasks, chat: "c1")
        XCTAssertEqual(strip.shown.count, 3)
        XCTAssertEqual(strip.hiddenCount, 2)
    }

    @MainActor func testToolIdsReadAsTitles() {
        XCTAssertEqual(InboxText.toolTitle("shell"), "Shell")
        XCTAssertEqual(InboxText.toolTitle("read_skill"), "Read skill")
        XCTAssertEqual(InboxText.toolTitle("mcp"), "MCP")
    }

    @MainActor func testPinnedFactsLimitsAreChecked() {
        XCTAssertTrue(PinnedFacts.isValid("a\n\n b "))
        XCTAssertFalse(PinnedFacts.isValid(Array(repeating: "x", count: 9).joined(separator: "\n")))
        XCTAssertEqual(PinnedFacts.firstTooLong(["ok", String(repeating: "x", count: 161)]), 2)
    }

    private func ask(_ id: TaskID, _ tasks: BackgroundTasks) async throws {
        try await end(id, .needsInput, progress: "Asked: Which folder?")
        await tasks.apply(envelope(id, .question(id: "q_1", text: "Which folder?", options: ["Docs"])))
    }

    func testAnAnswerIsDeliveredOnceUntilTheTaskMovesOn() async throws {
        try await begin("bg1")
        try await ask("bg1", tasks)
        tasks.answer("bg1", text: "Docs")
        tasks.answer("bg1", text: "Docs")
        tasks.answer("bg1", text: "Desktop")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard.steered, ["bg1:Docs"])
        XCTAssertTrue(tasks.answering.contains("bg1"))
        try await end("bg1", .running)
        await tasks.apply(envelope("bg1", .taskStatus(status: .running, reason: "resumed")))
        XCTAssertTrue(tasks.answering.isEmpty)
    }

    func testADismissedQuestionLeavesTheTaskWaitingAndComesBackWhenAskedAgain() async throws {
        try await begin("bg1")
        try await ask("bg1", tasks)
        tasks.dismiss("bg1")
        XCTAssertNil(tasks.activeQuestion)
        XCTAssertEqual(tasks.items.first?.status, .needsInput)
        tasks.reopen("bg1")
        XCTAssertNotNil(tasks.activeQuestion)
        tasks.dismiss("bg1")
        await tasks.apply(envelope("bg1", .question(id: "q_2", text: "Which folder?", options: [])))
        XCTAssertNotNil(tasks.activeQuestion)
    }

    func testAQuestionNobodyAnswersStopsItsTaskWithANotice() async throws {
        let quick = BackgroundTasks(store: store, questionLifetime: .milliseconds(40))
        quick.delegate = RecordingDelegate(heard: heard)
        quick.onNotice = { [heard] in heard.notices.append($0) }
        _ = try await store.create(TaskRecord(id: "bg1", origin: TaskRecord.backgroundOrigin, goal: "Sort the invoices"), events: [])
        await quick.apply(envelope("bg1", .taskCreated(goal: "Sort the invoices", origin: TaskRecord.backgroundOrigin)))
        try await ask("bg1", quick)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(heard.stopped, ["bg1"])
        try await end("bg1", .cancelled, outcome: .cancelled)
        await quick.apply(envelope("bg1", .taskStatus(status: .cancelled, reason: "cancelled")))
        XCTAssertEqual(heard.notices.last?.kind, .finished(ok: false, summary: "No answer came, so it was stopped"))
    }

    func testAnAnsweredQuestionIsNotStoppedLater() async throws {
        let quick = BackgroundTasks(store: store, questionLifetime: .milliseconds(100))
        quick.delegate = RecordingDelegate(heard: heard)
        _ = try await store.create(TaskRecord(id: "bg1", origin: TaskRecord.backgroundOrigin, goal: "Sort the invoices"), events: [])
        await quick.apply(envelope("bg1", .taskCreated(goal: "Sort the invoices", origin: TaskRecord.backgroundOrigin)))
        try await ask("bg1", quick)
        try await end("bg1", .running)
        await quick.apply(envelope("bg1", .taskStatus(status: .running, reason: "resumed")))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(heard.stopped.isEmpty)
    }

    func testTheLastTaskToSettleSaysSoOnce() async throws {
        var settled = 0
        tasks.onAllSettled = { settled += 1 }
        try await begin("a")
        try await begin("b")
        try await end("a", .completed, outcome: .completed, report: "Done.")
        await tasks.apply(envelope("a", .turnEnded(status: .completed, outcome: .completed)))
        XCTAssertEqual(settled, 0, "b is still working")
        try await end("b", .completed, outcome: .completed, report: "Done.")
        await tasks.apply(envelope("b", .turnEnded(status: .completed, outcome: .completed)))
        XCTAssertEqual(settled, 1)
    }
}
