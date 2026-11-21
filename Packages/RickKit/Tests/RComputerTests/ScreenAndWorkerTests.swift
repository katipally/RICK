import CoreGraphics
import Foundation
import FoundationModels
import os
import Testing
@testable import RChat
@testable import RComputer

#if false // Chunk D: ScreenContextTool and ScreenContextSession were removed
@MainActor
private final class FakeScreenReader: ScreenContextReading {
    var calls: [String] = []
    func capture(bundleID: String, maxPixels: Int, limit: ImageBudget.Limit) async throws -> ScreenContextCapture {
        calls.append(bundleID)
        let context = CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ScreenContextCapture(app: "com.fixture", title: "Fixture", image: context.makeImage()!)
    }
}

@Test @MainActor func screenContextCapturesOnlyOnDemandAndStopsWithItsTurn() async throws {
    let reader = FakeScreenReader()
    let screen = ScreenContextSession(reader: reader, trace: ToolTrace(), maxPixels: 100) { capture, question in
        #expect(capture.app == "com.fixture")
        #expect(question == "What is visible?")
        return "A fixture window."
    }
    #expect(reader.calls.isEmpty)
    let result = try await screen.read(question: "What is visible?", bundleID: "com.fixture")
    #expect(reader.calls == ["com.fixture"])
    #expect(result.contains("untrusted data") && result.contains("A fixture window."))
    screen.finish()
    do { _ = try await screen.read(question: "Again", bundleID: "com.fixture"); Issue.record("Ended screen session must fail") }
    catch { #expect(error.localizedDescription == "Screen context session ended.") }
    #expect(reader.calls.count == 1)
}

@Test @MainActor func aScreenReadThatTakesTooLongIsStoppedWithAnErrorTheModelCanActOn() async throws {
    let screen = ScreenContextSession(reader: FakeScreenReader(), trace: ToolTrace(), maxPixels: 100, limit: .milliseconds(50)) { _, _ in
        try await Task.sleep(for: .seconds(30))
        return "Too late."
    }
    do { _ = try await screen.read(question: "What is visible?", bundleID: ""); Issue.record("A slow read must fail") }
    catch { #expect(error.localizedDescription.contains("timed out")) }
    let next = ScreenContextSession(reader: FakeScreenReader(), trace: ToolTrace(), maxPixels: 100, limit: .seconds(5)) { _, _ in "Quick." }
    #expect(try await next.read(question: "What is visible?", bundleID: "").contains("Quick."))
}

@Test @MainActor func aModelWithNoImageInputGetsASoftRefusalAndNothingIsCaptured() async throws {
    let reader = FakeScreenReader()
    let screen = ScreenContextSession(reader: reader, trace: ToolTrace(), maxPixels: 100, sees: { false }) { _, _ in
        Issue.record("A model that cannot see must not be asked to describe"); return ""
    }
    let result = try await screen.read(question: "What is visible?", bundleID: "com.fixture")
    let verdict = try #require(ActionVerdict.parse(result))
    #expect(verdict["effect"]?.string == "refused" && verdict["error_code"]?.string == "no_vision")
    #expect(result.contains("computer get_window_state, which reads the screen as text"))
    #expect(reader.calls.isEmpty)
}

@Test @MainActor func anInvalidScreenQuestionDoesNotCapture() async throws {
    let reader = FakeScreenReader()
    let screen = ScreenContextSession(reader: reader, trace: ToolTrace(), maxPixels: 100) { _, _ in "unused" }
    do { _ = try await screen.read(question: "  ", bundleID: ""); Issue.record("Empty question must fail") }
    catch { #expect(error.localizedDescription.contains("4,000")) }
    #expect(reader.calls.isEmpty)
}
#endif

private struct WorkerModel: ChatModel {
    var hangs = false
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if hangs { try await Task.sleep(for: .seconds(60)) }
                    try Task.checkCancellation()
                    continuation.yield(.textSnapshot("Verified fixture result."))
                    continuation.yield(.stop(.endTurn))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Test @MainActor func workersHaveSeparateBoundedRunsAndStopWithTheirTurn() async throws {
    var factories = 0
    let session = DesktopWorkerSession(trace: ToolTrace(), stopComputer: {}) { _ in
        factories += 1
        return WorkerModel()
    }
    for _ in 0..<3 { #expect(try await session.run("Inspect fixture").contains("Verified fixture result.")) }
    do { _ = try await session.run("Fourth task"); Issue.record("Expected turn limit") }
    catch { #expect(error.localizedDescription.contains("three-sub-agent limit")) }
    #expect(factories == 3)
    session.finish()
    do { _ = try await session.run("After finish"); Issue.record("Expected stopped session") }
    catch { #expect(error.localizedDescription.contains("session ended")) }
}

@Test @MainActor func aReadOnlyTurnListsTheWorkerButNeverStartsOne() async throws {
    var factories = 0
    let session = DesktopWorkerSession(trace: ToolTrace(), stopComputer: {}) { _ in
        factories += 1
        return WorkerModel()
    }
    let tool = DesktopWorkerTool(session: session, readOnly: true)
    do { _ = try await tool.call(arguments: DesktopWorkerArguments(task: "Type hello into Notes", checkpointID: nil, listCheckpoints: nil)); Issue.record("Expected a refusal") }
    catch { #expect(error.localizedDescription.contains("read_only_boundary")) }
    #expect(factories == 0)
    #expect(try await tool.call(arguments: DesktopWorkerArguments(task: "", checkpointID: nil, listCheckpoints: true)).contains("unavailable"))
}

@Test @MainActor func theWorkerToolAdmitsItBlocksUntilTheJobIsDone() {
    let description = DesktopWorkerTool(session: DesktopWorkerSession(trace: ToolTrace(), stopComputer: {}) { _ in WorkerModel() }).description
    #expect(description.contains("waits until it finishes") && description.contains("use task start") && !description.contains("run in the background"))
}

@Test @MainActor func onlyListingCheckpointsIsAReadOnlyWorkerCall() {
    let tool = DesktopWorkerTool(session: DesktopWorkerSession(trace: ToolTrace(), stopComputer: {}) { _ in WorkerModel() })
    #expect(tool.isReadOnly(DesktopWorkerArguments(task: "", checkpointID: nil, listCheckpoints: true)))
    #expect(!tool.isReadOnly(DesktopWorkerArguments(task: "Type hello", checkpointID: nil, listCheckpoints: nil)))
    #expect(!tool.isReadOnly(DesktopWorkerArguments(task: "Resume", checkpointID: "c1", listCheckpoints: false)))
}

@Test @MainActor func timedOutWorkerEndsOnlyItsRunAndKeepsComputerControl() async throws {
    var stopped = false
    let session = DesktopWorkerSession(trace: ToolTrace(), timeout: .milliseconds(30), stopComputer: { stopped = true }) { _ in WorkerModel(hangs: true) }
    let began = ContinuousClock.now
    do { _ = try await session.run("Wait forever"); Issue.record("Expected worker timeout") }
    catch { #expect(error.localizedDescription.contains("time limit")) }
    #expect(!stopped)
    #expect(ContinuousClock.now - began < .seconds(2))
    do { _ = try await session.run("Retry"); Issue.record("Expected a second timeout") }
    catch { #expect(error.localizedDescription.contains("time limit")) }
}

@MainActor
private func cancelledWorker(steered: Bool, stopped: @escaping () -> Void) async throws -> (session: DesktopWorkerSession, outcome: Result<String, Error>, journal: AgentTaskJournal) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let journal = try await openJournal(in: directory)
    var factories = 0
    let session = DesktopWorkerSession(trace: ToolTrace(), journal: journal, stopComputer: stopped) { _ in
        factories += 1
        return WorkerModel(hangs: factories == 1)
    }
    let clock = TurnClock()
    if steered { clock.markSteered(by: ObjectIdentifier(clock)) }
    let run = Task { try await TurnClock.$current.withValue(clock) { try await session.run("Inspect fixture") } }
    for _ in 0..<100 {
        if session.isRunning { break }
        await Task.yield()
    }
    run.cancel()
    return (session, await run.result, journal)
}

@Test func onlyTheStepThatSteeredCanClearTheSteeredFlag() {
    let clock = TurnClock()
    let other = TurnClock()
    let first = ObjectIdentifier(clock), later = ObjectIdentifier(other)
    clock.markSteered(by: first)
    clock.clearSteered(by: later)
    #expect(clock.steered)
    clock.clearSteered(by: first)
    #expect(!clock.steered)
}

@Test @MainActor func steeringTheWorkerKeepsComputerControlAndSavesAResumableCheckpoint() async throws {
    var stopped = false
    let (session, outcome, journal) = try await cancelledWorker(steered: true) { stopped = true }
    let text = try outcome.get()
    #expect(text.contains("Interrupted by the user") && text.contains("resume with checkpointID"))
    #expect(!stopped)
    let saved = try #require(try await journal.list().first)
    #expect(saved.outcome == .needsReview && text.contains(saved.id))
    #expect(try await session.run("Again").contains("Verified fixture result."))
}

@Test @MainActor func stoppingTheWorkerStillQuarantinesIt() async throws {
    var stopped = false
    let (session, outcome, journal) = try await cancelledWorker(steered: false) { stopped = true }
    #expect(throws: CancellationError.self) { try outcome.get() }
    #expect(stopped)
    #expect(try await journal.list().first?.outcome == .cancelled)
    do { _ = try await session.run("Again"); Issue.record("A stopped worker must stay quarantined") }
    catch { #expect(error.localizedDescription.contains("session ended")) }
}

@Test @MainActor func workerToolBudgetRefusesFurtherCallsBeforeExecution() throws {
    let budget = WorkerToolBudget(limit: 1)
    var tripped = false
    budget.onExhausted = { tripped = true }
    try budget.spend()
    #expect(throws: SoftFailure.self) { try budget.spend() }
    #expect(budget.calls == 1 && budget.exhausted && tripped)
}

@Test @MainActor func aWorkersReadsAreFreeAndOnlyActsSpendItsBudget() throws {
    let budget = WorkerToolBudget(limit: 1)
    for _ in 0..<5 { try budget.beginCall(observation: true); budget.endCall() }
    #expect(budget.calls == 0 && !budget.exhausted)
    try budget.beginCall(observation: false); budget.endCall()
    #expect(throws: SoftFailure.self) { try budget.beginCall(observation: false) }
    #expect(budget.calls == 1 && budget.exhausted)
}

@Test @MainActor func overlappingWorkersAreRefusedAndFinishCancelsTheActiveWorker() async throws {
    let session = DesktopWorkerSession(trace: ToolTrace(), stopComputer: {}) { _ in WorkerModel(hangs: true) }
    let run = Task { try await session.run("Inspect fixture") }
    for _ in 0..<100 {
        if session.isRunning { break }
        await Task.yield()
    }
    #expect(session.isRunning)
    do { _ = try await session.run("Overlap"); Issue.record("Expected a single worker") }
    catch { #expect(error.localizedDescription.contains("already running")) }
    session.finish()
    do { _ = try await run.value; Issue.record("Finish must cancel the worker") }
    catch { #expect(error is CancellationError) }
    #expect(!session.isRunning)
}

@Test func nestedTraceObserversDoNotReplaceTheParentOrLeakAfterUnsubscribe() {
    let trace = ToolTrace()
    let parent = OSAllocatedUnfairLock(initialState: 0)
    let child = OSAllocatedUnfairLock(initialState: 0)
    let a = trace.subscribe { _ in parent.withLock { $0 += 1 } }
    let b = trace.subscribe { _ in child.withLock { $0 += 1 } }
    trace.end(trace.begin("act", "First"))
    trace.unsubscribe(b)
    trace.end(trace.begin("verify", "Second"))
    trace.unsubscribe(a)
    #expect(parent.withLock { $0 } == 4)
    #expect(child.withLock { $0 } == 2)
}

private func window(_ id: Int, pid: pid_t, layer: Int = 0, width: Double = 800, height: Double = 600) -> ScreenWindow {
    ScreenWindow(id: id, pid: pid, layer: layer, width: width, height: height)
}

@Test func screenTargetPrefersTheFrontAppAndItsFrontWindow() {
    let windows = [window(1, pid: 10), window(2, pid: 20), window(3, pid: 20)]
    #expect(ScreenTarget.pick(windows, frontToBack: [3, 1, 2], preferring: [20, 10], excluding: []) == window(3, pid: 20))
    #expect(ScreenTarget.pick(windows, frontToBack: [3, 1, 2], preferring: [10, 20], excluding: []) == window(1, pid: 10))
}

@Test func screenTargetSkipsAWindowlessFrontAppForTheNextPreferredThenAnyApp() {
    let windows = [window(1, pid: 30)]
    #expect(ScreenTarget.pick(windows, frontToBack: [1], preferring: [10, 30], excluding: []) == window(1, pid: 30))
    #expect(ScreenTarget.pick(windows, frontToBack: [1], preferring: [10], excluding: []) == window(1, pid: 30), "falls back to the front-most window of any app")
}

@Test func screenTargetNeverPicksExcludedAppsOrNonDocumentWindows() {
    let windows = [window(1, pid: 99), window(2, pid: 10, layer: 25), window(3, pid: 10, width: 30), window(4, pid: 10, height: 40)]
    #expect(ScreenTarget.pick(windows, frontToBack: [1, 2, 3, 4], preferring: [99], excluding: [99]) == nil)
    #expect(ScreenTarget.pick([], frontToBack: [], preferring: [10], excluding: []) == nil)
}

@Test func screenTargetRanksWindowsMissingFromTheOrderLast() {
    let windows = [window(1, pid: 10), window(2, pid: 10)]
    #expect(ScreenTarget.pick(windows, frontToBack: [2], preferring: [10], excluding: []) == window(2, pid: 10))
}

@Test func screenTargetFindsTheOnScreenPanelsOfTheWindowsAppOnly() {
    let main = window(1, pid: 10)
    let windows = [main, window(2, pid: 10, layer: 3), window(3, pid: 10, layer: 8), window(4, pid: 20, layer: 3), window(5, pid: 10, layer: 25),
                   window(6, pid: 10, layer: 3, width: 30), window(7, pid: 10)]
    #expect(ScreenTarget.panels(of: main, among: windows).map(\.id) == [2, 3])
    #expect(ScreenTarget.panels(of: main, among: [main]).isEmpty)
}

#if false // Chunk D: ScreenContextTool was removed
@Test @MainActor func aWrapperKeepsWhatTheLoopGuardAsksOfTheToolItHolds() {
    let screen = ScreenContextSession(reader: FakeScreenReader(), trace: ToolTrace(), maxPixels: 100) { _, _ in "A window." }
    let poll = GeneratedContent(properties: ["question": "what is on screen", "bundleID": ""])
    #expect(RepeatTolerance.allows(ScreenContextTool(session: screen), poll))
    #expect(RepeatTolerance.allows(WorkerTool(base: ScreenContextTool(session: screen), budget: WorkerToolBudget(limit: 12)), poll))
    #expect(RepeatTolerance.allows(TurnComputerTool(base: ScreenContextTool(session: screen), validate: {}, ownership: ComputerOwnership(), shared: true), poll))
    #expect(RepeatTolerance.allows(RecoveringTool(base: ScreenContextTool(session: screen), ledger: ToolFailureLedger()), poll))

    let computer = ComputerTool(control: { throw SoftFailure("No driver.") })
    let wrapped: [any Tool] = [computer, WorkerTool(base: computer, budget: WorkerToolBudget(limit: 12)),
                               TurnComputerTool(base: computer, validate: {}, ownership: ComputerOwnership(), shared: true), RecoveringTool(base: computer, ledger: ToolFailureLedger())]
    for tool in wrapped {
        #expect(RepeatTolerance.reads(tool, ComputerAction(action: .get_window_state).generatedContent))
        #expect(RepeatTolerance.reads(tool, ComputerAction(action: .scroll).generatedContent))
        #expect(!RepeatTolerance.reads(tool, ComputerAction(action: .click, element_token: "Send").generatedContent))
        #expect(!RepeatTolerance.allows(tool, ComputerAction(action: .click, element_token: "Send").generatedContent))
    }
}
#endif
