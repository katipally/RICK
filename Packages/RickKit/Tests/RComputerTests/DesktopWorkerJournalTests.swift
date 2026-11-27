import Foundation
import RHome
import RStore
import Testing
@testable import RChat
@testable import RComputer
import RTestSupport

@Test @MainActor func resumedWorkersMustObserveBeforeAnyFurtherInput() async throws {
    let budget = WorkerToolBudget(limit: 12)
    budget.requiresObservation = true
    do { try await budget.before("computer.press", observation: false); Issue.record("Resume cannot start with input") }
    catch { #expect(error.localizedDescription.contains("Read current app/page state")) }
    try await budget.before("computer.inspect", observation: true)
    try await budget.after("computer.inspect", observation: true)
    try await budget.before("computer.press", observation: false)
    #expect(!budget.requiresObservation)
}

private struct ClaimingWorker: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.textSnapshot("Done, without looking."))
            continuation.yield(.stop(.endTurn))
            continuation.finish()
        }
    }
}

@Test @MainActor func recoveredWorkerCannotClaimCompletionWithoutLookingAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try await openJournal(in: root)
    let record = try await journal.start(goal: "Original task")
    try await journal.finish(id: record.id, outcome: .cancelled, report: "Some input may have landed.")
    let session = DesktopWorkerSession(trace: ToolTrace(), journal: journal, stopComputer: {}) { _ in ClaimingWorker() }
    do { _ = try await session.run("", resuming: record.id); Issue.record("Completion without a new observation must fail") }
    catch { #expect(error.localizedDescription.contains("without a fresh observation")) }
    let after = try await journal.read(record.id)
    #expect(after.outcome == .needsReview && after.goal == "Original task")
    #expect(try await session.checkpoints().contains(record.id))
}

@Test @MainActor func checkpointsLeaveOutTelegramTurns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TaskStore(database: try await RickDatabase.open(directory: root))
    let journal = AgentTaskJournal(store: store)
    let delegated = try await journal.start(goal: "Delegated")
    let phone = try await store.create(TaskRecord(origin: TaskRecord.telegramOrigin, goal: "From the phone"), events: [.taskCreated(goal: "From the phone", origin: TaskRecord.telegramOrigin)])
    let listed = try await DesktopWorkerSession(trace: ToolTrace(), journal: journal, stopComputer: {}) { _ in ClaimingWorker() }.checkpoints()
    #expect(listed.contains(delegated.id) && !listed.contains(phone.id))
}

@Test @MainActor func workerToolCallsCheckpointAndMarkInputOutwardBeforeDispatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try await openJournal(in: root)
    let record = try await journal.start(goal: "Fixture")
    let budget = WorkerToolBudget(limit: 12)
    budget.journal = journal; budget.checkpointID = record.id
    try await budget.before("computer.inspect", observation: true)
    var now = try await journal.read(record.id)
    #expect(now.pendingTool == "computer.inspect" && now.outwardAt == nil)
    try await budget.after("computer.inspect", observation: true)
    now = try await journal.read(record.id)
    #expect(now.pendingTool == nil && now.progress.contains("returned") && now.lastSeq == 6)
    try await budget.before("computer.press", observation: false)
    now = try await journal.read(record.id)
    #expect(now.pendingTool == "computer.press" && now.outwardAt != nil)
}

private actor Events {
    var all: [RickEvent] = []
    func add(_ event: RickEvent) { all.append(event) }
}

@Test @MainActor func aSubAgentIsAChildTaskUnderItsParentAndReportsChildEventsOnTheStream() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try await openJournal(in: root)
    let parent = try await journal.start(goal: "Chat turn")
    let trace = ToolTrace()
    let seen = Events()
    trace.attach { if case .child(let event) = $0 { Task { await seen.add(event) } } }
    let session = DesktopWorkerSession(trace: trace, journal: journal, stopComputer: {}, parentTaskID: parent.id) { _ in ClaimingWorker() }
    _ = try? await session.run("Do the thing")
    let child = try #require(try await journal.list().first { $0.id != parent.id })
    #expect(child.parentID == parent.id && child.rootID == parent.id && child.origin == "subagent")
    try await Task.sleep(for: .milliseconds(50))
    let events = await seen.all
    #expect(events.count == 2)
    if case .childStarted(let id, let goal) = events[0] { #expect(id == child.id && goal == "Do the thing") } else { Issue.record("no start") }
    if case .childEnded(let id, _, _) = events[1] { #expect(id == child.id) } else { Issue.record("no end") }
}

@Test func aSubAgentCannotStartAnotherSubAgentAndACrashedChildIsNeverRerun() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try await openJournal(in: root)
    let parent = try await journal.start(goal: "Top")
    let child = try await journal.start(goal: "Child", parent: parent.id)
    await #expect(throws: SoftFailure.self) { _ = try await journal.start(goal: "Grandchild", parent: child.id) }
    try await journal.recoverInterrupted()
    let after = try await journal.read(child.id)
    #expect(after.status == .failed && after.outcome == .interrupted && after.restarts == 0)
    #expect(try await journal.read(parent.id).status == .queued)
}

@Test @MainActor func cancellingTheParentCancelsTheRunningChildAndReportsItsEnd() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try await openJournal(in: root)
    let parent = try await journal.start(goal: "Top")
    let trace = ToolTrace()
    let seen = Events()
    trace.attach { if case .child(let event) = $0 { Task { await seen.add(event) } } }
    let session = DesktopWorkerSession(trace: trace, journal: journal, stopComputer: {}, parentTaskID: parent.id) { _ in HangingWorker() }
    let run = Task { try await session.run("Long job") }
    for _ in 0..<200 where (try? await journal.list().isEmpty) != false { try await Task.sleep(for: .milliseconds(5)) }
    run.cancel()
    _ = await run.result
    let child = try #require(try await journal.list().first)
    #expect(child.outcome == .cancelled)
    try await Task.sleep(for: .milliseconds(50))
    #expect(await seen.all.contains { if case .childEnded(_, .cancelled, _) = $0 { true } else { false } })
}

@Test @MainActor func aSubAgentsApprovalsAreAuditedUnderTheChildTask() async throws {
    let audit = RecordingAudit()
    let url = TestScratch.url("rick-approver-\(UUID().uuidString).json")
    let settings = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    let approver = Approver(settings: settings, presenter: AlwaysAllow(), audit: audit, sessionPass: .declined)
    _ = try await SubAgentContext.$taskID.withValue("child-1") {
        try await approver.authorize(ApprovalRequest(tool: "computer", action: "act", summary: "Press", risk: .destructive, taskID: "parent-1"))
    }
    let rows = await audit.rows
    #expect(rows.allSatisfy { $0.taskID == "child-1" && $0.caller == "subagent" } && !rows.isEmpty)
}

private actor RecordingAudit: AuditLogging {
    var rows: [AuditEntry] = []
    func append(_ entry: AuditEntry) async throws -> Int64 { rows.append(entry); return Int64(rows.count) }
}

@MainActor private struct AlwaysAllow: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .allowOnce }
}

private struct HangingWorker: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do { try await Task.sleep(for: .seconds(60)) } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
