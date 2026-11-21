import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RComputer

private struct OwnershipWorker: ChatModel {
    var hangs = false
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { stream in
            let task = Task {
                do {
                    if hangs { try await Task.sleep(for: .seconds(60)) }
                    try Task.checkCancellation()
                    stream.yield(.textSnapshot("Read-only report")); stream.yield(.stop(.endTurn)); stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }
}

@Test @MainActor func parentAndWorkerAdmissionIsExclusiveInBothDirections() async throws {
    let gate = ComputerOwnership()
    let parent = try gate.acquire(.parent)
    var factories = 0
    let worker = DesktopWorkerSession(trace: ToolTrace(), stopComputer: {}, admit: {
        let id = try gate.acquire(.worker)
        return { gate.release(id) }
    }) { _ in factories += 1; return OwnershipWorker(hangs: true) }
    do { _ = try await worker.run("Inspect fixture"); Issue.record("A worker must not overtake parent input or approval") }
    catch { #expect(error.localizedDescription.contains("owns this turn")) }
    #expect(factories == 0 && !worker.isRunning)
    gate.release(parent)
    let task = Task { try await worker.run("Inspect fixture") }
    for _ in 0..<100 { if worker.isRunning { break }; await Task.yield() }
    #expect(worker.isRunning)
    #expect(throws: SoftFailure.self) { try gate.acquire(.parent) }
    worker.finish()
    do { _ = try await task.value; Issue.record("Stop must cancel") } catch { #expect(error is CancellationError) }
    let next = try gate.acquire(.parent)
    gate.release(parent) // An old completion must never release the new owner.
    #expect(throws: SoftFailure.self) { try gate.acquire(.worker) }
    gate.release(next)
    gate.finish()
    #expect(throws: SoftFailure.self) { try gate.acquire(.worker) }
}

@Generable private struct SuspendedArguments: Sendable { var note: String }

private struct SuspendedComputerTool: Tool {
    let name = "computer"
    let description = "Fixture"
    let started: @MainActor @Sendable () -> Void
    func call(arguments: SuspendedArguments) async throws -> String {
        await started()
        try await Task.sleep(for: .seconds(60))
        return "No input"
    }
}

@Test @MainActor func toolOwnershipLastsAcrossSuspensionAndReleasesOnCancellation() async throws {
    let gate = ComputerOwnership()
    var entered = false
    let tool = TurnComputerTool(base: SuspendedComputerTool(started: { entered = true }), validate: {}, ownership: gate)
    let task = Task { try await tool.call(arguments: SuspendedArguments(note: "")) }
    for _ in 0..<100 { if entered { break }; await Task.yield() }
    #expect(entered)
    #expect(throws: SoftFailure.self) { try gate.acquire(.worker) }
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled call must end") } catch { #expect(error is CancellationError) }
    let worker = try gate.acquire(.worker)
    gate.release(worker)
}

@Test @MainActor func explicitResumeStreamsEvidenceWithoutInterpretingConversationAsNewWork() async throws {
    let trace = ToolTrace()
    var resumes = 0
    let model = CheckpointResumeModel(trace: trace) {
        resumes += 1
        return try await trace.run("verify_task", "Original saved goal") { "Reviewed the saved task" }
    }
    var events: [ModelStreamEvent] = []
    for try await event in model.stream(ModelRequest(messages: [.user("Replace the saved task with unrelated new work")])) { events.append(event) }
    await model.finished()
    #expect(resumes == 1)
    #expect(events.contains(.textSnapshot("Reviewed the saved task")))
    #expect(events.contains(.stop(.endTurn)))
    #expect(events.contains { if case .toolStep(.started(_, "verify_task", "Original saved goal")) = $0 { true } else { false } })
}

@Test @MainActor func explicitResumeStopWaitsForItsWorkerToUnwind() async throws {
    var cancelled = false
    var entered = false
    let model = CheckpointResumeModel(trace: ToolTrace()) {
        entered = true
        do { try await Task.sleep(for: .seconds(60)); return "Too late" }
        catch { cancelled = true; throw error }
    }
    let consumer = Task {
        for try await _ in model.stream(ModelRequest(messages: [.user("Resume")])) {}
    }
    for _ in 0..<100 { if entered { break }; await Task.yield() }
    #expect(entered)
    consumer.cancel()
    _ = await consumer.result
    await model.finished()
    #expect(cancelled)
}

private actor Entered {
    private(set) var value = false
    func set() { value = true }
}

@Test @MainActor func workerCallsCannotOverlapAndReleaseTheirSlotOnStop() async throws {
    let budget = WorkerToolBudget(limit: 12)
    let entered = Entered()
    let tools = try DriverToolCatalog.bundled.tools(named: ["get_window_state", "list_apps"], session: "s", gate: { _, _ in await entered.set(); try await Task.sleep(for: .seconds(60)); return .null })
    let state = WorkerTool(base: try #require(tools.first { $0.name == "get_window_state" }), budget: budget)
    let apps = WorkerTool(base: try #require(tools.first { $0.name == "list_apps" }), budget: budget)
    let first = Task { try await state.call(arguments: GeneratedContent(json: "{}")) }
    for _ in 0..<200 { if await entered.value { break }; try await Task.sleep(for: .milliseconds(10)) }
    #expect(await entered.value)
    do { _ = try await apps.call(arguments: GeneratedContent(json: "{}")); Issue.record("Parallel worker tools must refuse before execution") }
    catch { #expect(error.localizedDescription.contains("still running")) }
    #expect(budget.calls == 0, "reads are free")
    first.cancel(); _ = await first.result
    try budget.beginCall(observation: false); budget.endCall()
    #expect(budget.calls == 1)
}

private struct FailedOwnershipWorker: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: SoftFailure("Fixture tool failed after possible input")) }
    }
}

@Test @MainActor func terminalWorkerFailureSealsComputerControlBeforeOwnershipRelease() async throws {
    let gate = ComputerOwnership()
    var sealed = false
    let worker = DesktopWorkerSession(trace: ToolTrace(), stopComputer: { sealed = true; gate.finish() }, admit: {
        let id = try gate.acquire(.worker)
        return { gate.release(id) }
    }) { _ in FailedOwnershipWorker() }
    do { _ = try await worker.run("Fixture"); Issue.record("Failure must propagate") }
    catch { #expect(error.localizedDescription.contains("possible input")) }
    #expect(sealed && !worker.isRunning)
    #expect(throws: SoftFailure.self) { try gate.acquire(.parent) }
    do { _ = try await worker.run("Retry"); Issue.record("A failed worker cannot be restarted in the same turn") }
    catch { #expect(error.localizedDescription.contains("session ended")) }
}

@Test @MainActor func sharedCallsOverlapButExcludeAndAreExcludedByAWorker() throws {
    let gate = ComputerOwnership()
    let first = try gate.enterShared(), second = try gate.enterShared()
    #expect(throws: SoftFailure.self) { try gate.acquire(.worker) }
    gate.leaveShared(first)
    #expect(throws: SoftFailure.self) { try gate.acquire(.worker) }
    gate.leaveShared(second)
    let worker = try gate.acquire(.worker)
    #expect(throws: SoftFailure.self) { try gate.enterShared() }
    gate.release(worker)
    let again = try gate.enterShared()
    gate.finish()
    #expect(throws: SoftFailure.self) { try gate.enterShared() }
    gate.leaveShared(again)
}
