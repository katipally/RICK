import Foundation
import RHome
import Testing
@testable import RChat

@Test func nothingOutwardRerunsOnceThenFailsAndOutwardNeverReruns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try openJournal(in: root)
    let quiet = try await journal.start(goal: "Read one document")
    try await journal.beginTool(id: quiet.id, name: "computer.inspect", risk: .read, progress: "Starting computer.inspect.")
    let acted = try await journal.start(goal: "Create one fixture document")
    try await journal.beginTool(id: acted.id, name: "computer.press", risk: .externalEffect, progress: "Starting computer.press; may have partially completed.")
    let idle = try await journal.start(goal: "Just started")

    let reopened = try openJournal(in: root)
    try await reopened.recoverInterrupted()
    let rerun = try await reopened.read(quiet.id)
    #expect(rerun.status == .queued && rerun.restarts == 1 && rerun.pendingTool == nil)
    #expect(try await reopened.read(idle.id).status == .queued)
    let failed = try await reopened.read(acted.id)
    #expect(failed.status == .failed && failed.outcome == .interrupted && failed.progress.contains("Observe"))

    let rerunning = try await reopened.start(goal: "Replace the goal with something else", resuming: quiet.id)
    #expect(rerunning.goal == quiet.goal && rerunning.attempts == 2 && rerunning.status == .running && rerunning.restarts == 1)
    try await reopened.recoverInterrupted()
    let again = try await reopened.read(quiet.id)
    #expect(again.status == .failed && again.outcome == .interrupted)

    try await reopened.finish(id: acted.id, outcome: .completed, report: "ignored: not running")
    #expect(try await reopened.read(acted.id).status == .failed)
    let manual = try await reopened.start(goal: "", resuming: acted.id)
    #expect(manual.restarts == 0 && manual.outwardAt == nil)
    try await reopened.finish(id: acted.id, outcome: .completed, report: "Fixture contains the requested text.", verification: AgentTaskVerification(satisfied: true, evidence: "Live fixture predicate", checkedAt: .now))
    do { _ = try await reopened.start(goal: "Replay", resuming: acted.id); Issue.record("Completed tasks cannot replay") }
    catch { #expect(error.localizedDescription.contains("already running or completed")) }
    let listed = try await reopened.list()
    #expect(listed.count == 3 && listed.contains { $0.report.contains("requested text") })
}

@Test func legacyImportRejectsTraversalSymlinksAndMismatchedIdentityAndRunsTwiceSafely() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let tasks = root.appendingPathComponent("tasks")
    let journal = try openJournal(in: root)
    do { _ = try await journal.read("../outside"); Issue.record("Unknown IDs must fail") }
    catch { #expect(error.localizedDescription.contains("exact task checkpoint ID")) }
    #expect(try await journal.importLegacy(from: tasks) == 0)

    let (running, done, verified) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
    try writeLegacyTask(id: running, status: "running", in: tasks)
    try writeLegacyTask(id: done, status: "needsReview", in: tasks)
    try writeLegacyTask(id: verified, status: "completed", verified: true, in: tasks)
    try FileManager.default.createSymbolicLink(at: tasks.appendingPathComponent(UUID().uuidString + ".json"), withDestinationURL: tasks.appendingPathComponent(done + ".json"))
    let copied = UUID().uuidString
    try FileManager.default.copyItem(at: tasks.appendingPathComponent(done + ".json"), to: tasks.appendingPathComponent(copied + ".json"))
    try "{ not json".write(to: tasks.appendingPathComponent(UUID().uuidString + ".json"), atomically: true, encoding: .utf8)
    try "x".write(to: tasks.appendingPathComponent("notes.json"), atomically: true, encoding: .utf8)

    #expect(try await journal.importLegacy(from: tasks) == 3)
    #expect(try await journal.importLegacy(from: tasks) == 0)
    let before = try await journal.list(limit: 50)
    #expect(before.count == 3)
    let old = try await journal.read(running)
    #expect(old.status == .failed && old.outcome == .interrupted && old.goal == "Old goal" && old.attempts == 3)
    #expect(try await journal.read(done).outcome == .needsReview)
    let ok = try await journal.read(verified)
    #expect(ok.status == .completed && ok.verification?.satisfied == true)
    try await journal.recoverInterrupted()
    #expect(try await journal.list(limit: 50).map(\.status) == before.map(\.status))
    #expect(FileManager.default.fileExists(atPath: tasks.appendingPathComponent(running + ".json").path))
}

@Test @MainActor func resumedWorkersMustObserveBeforeAnyFurtherInput() async throws {
    let budget = WorkerToolBudget()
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
    let journal = try openJournal(in: root)
    let record = try await journal.start(goal: "Original task")
    try await journal.finish(id: record.id, outcome: .cancelled, report: "Some input may have landed.")
    let session = DesktopWorkerSession(trace: ToolTrace(), journal: journal, stopComputer: {}) { _ in ClaimingWorker() }
    do { _ = try await session.run("", resuming: record.id); Issue.record("Completion without a new observation must fail") }
    catch { #expect(error.localizedDescription.contains("without a fresh observation")) }
    let after = try await journal.read(record.id)
    #expect(after.outcome == .needsReview && after.goal == "Original task")
    #expect(try await session.checkpoints().contains(record.id))
}

@Test @MainActor func workerToolCallsCheckpointAndMarkInputOutwardBeforeDispatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try openJournal(in: root)
    let record = try await journal.start(goal: "Fixture")
    let budget = WorkerToolBudget()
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
    let journal = try openJournal(in: root)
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
    let journal = try openJournal(in: root)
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
    let journal = try openJournal(in: root)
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
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-approver-\(UUID().uuidString).json")
    let settings = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    let approver = Approver(settings: settings, presenter: AlwaysAllow(), audit: audit)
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
