import Foundation
import Testing
@testable import RChat

@Test func checkpointsSurviveRestartAndResumeOnlyTheOriginalGoal() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = AgentTaskJournal(directory: root)
    let initial = try await journal.start(goal: "Create one fixture document")
    try await journal.progress(id: initial.id, "Starting computer.press; may have partially completed.")
    let reopened = AgentTaskJournal(directory: root)
    try await reopened.recoverInterrupted()
    let recovered = try await reopened.read(initial.id)
    #expect(recovered.status == .interrupted)
    #expect(recovered.progress.contains("observe") || recovered.progress.contains("Observe"))
    let resumed = try await reopened.start(goal: "Replace the goal with something else", resuming: initial.id)
    #expect(resumed.goal == initial.goal)
    #expect(resumed.attempts == 2 && resumed.status == .running)
    try await reopened.finish(id: initial.id, status: .completed, report: "Fixture contains the requested text.", verification: AgentTaskVerification(satisfied: true, evidence: "Live fixture predicate", checkedAt: .now))
    do { _ = try await reopened.start(goal: "Replay", resuming: initial.id); Issue.record("Completed tasks cannot replay") }
    catch { #expect(error.localizedDescription.contains("already running or completed")) }
    let listed = try await reopened.list()
    #expect(listed.count == 1 && listed[0].report.contains("requested text"))
    let permissions = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(initial.id + ".json").path)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)
}

@Test func journalRejectsPathTraversalSymlinksAndMismatchedIdentity() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = AgentTaskJournal(directory: root)
    do { _ = try await journal.read("../outside"); Issue.record("Path traversal must fail") }
    catch { #expect(error.localizedDescription.contains("exact task checkpoint ID")) }
    let record = try await journal.start(goal: "Fixture")
    let linkID = UUID().uuidString
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(linkID + ".json"), withDestinationURL: root.appendingPathComponent(record.id + ".json"))
    do { _ = try await journal.read(linkID); Issue.record("Symlinks must fail") }
    catch { #expect(error.localizedDescription.contains("regular bounded file")) }
    let otherID = UUID().uuidString
    try FileManager.default.copyItem(at: root.appendingPathComponent(record.id + ".json"), to: root.appendingPathComponent(otherID + ".json"))
    do { _ = try await journal.read(otherID); Issue.record("Copied IDs must not alias") }
    catch { #expect(error.localizedDescription.contains("identity mismatch")) }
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
    let journal = AgentTaskJournal(directory: root)
    let record = try await journal.start(goal: "Original task")
    try await journal.finish(id: record.id, status: .cancelled, report: "Some input may have landed.")
    let session = OnDemandAgentSession(trace: ToolTrace(), journal: journal, stopComputer: {}) { _ in ClaimingWorker() }
    do { _ = try await session.run("", resuming: record.id); Issue.record("Completion without a new observation must fail") }
    catch { #expect(error.localizedDescription.contains("without a fresh observation")) }
    let after = try await journal.read(record.id)
    #expect(after.status == .needsReview && after.goal == "Original task")
    #expect(try await session.checkpoints().contains(record.id))
}
