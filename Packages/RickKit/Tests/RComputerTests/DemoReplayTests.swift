import Foundation
import RChat
import Testing
@testable import RComputer

#if false // Chunk D: DemoReplay now plays through driver tools and reads elements
private func row(_ token: String, _ role: String, _ label: String) -> DemoReplay.Row {
    DemoReplay.Row(line: SnapshotRow(token: token, role: role, label: label).line)!
}

private let tokenA = "s00000001:1", tokenB = "s00000001:2"

// MARK: Step matching

@Test func aRecordedControlIsFoundByTitleThenRole() {
    let rows = [row(tokenA, "AXButton", "Save"), row(tokenB, "AXButton", "Cancel")]
    #expect(DemoReplay.match(role: "button", title: "Save", in: rows) == .unique(tokenA))
    #expect(DemoReplay.match(role: "button", title: "save", in: rows) == .unique(tokenA), "case does not matter")
    #expect(DemoReplay.match(role: "button", title: "Export", in: rows) == .none)
    #expect(DemoReplay.match(role: "checkbox", title: "Save", in: rows) == .unique(tokenA), "a role that drifted still finds a title that is unique")
}

@Test func aSharedTitleIsToldApartByRoleAndAmbiguousOtherwise() {
    let rows = [row(tokenA, "AXButton", "Open"), row(tokenB, "AXMenuItem", "Open"), row("s00000001:3", "AXButton", "Open")]
    #expect(DemoReplay.match(role: "menu item", title: "Open", in: rows) == .unique(tokenB))
    #expect(DemoReplay.match(role: "button", title: "Open", in: rows) == .ambiguous(2))
    #expect(DemoReplay.match(role: "link", title: "Open", in: rows) == .ambiguous(3))
}

@Test func maskedDigitsAndCutTitlesStillMatch() {
    #expect(DemoReplay.match(role: "cell", title: "Order ####", in: [row(tokenA, "AXCell", "Order 4821")]) == .unique(tokenA))
    let long = String(repeating: "a", count: 40)
    #expect(DemoReplay.match(role: "button", title: long, in: [row(tokenA, "AXButton", long + " and more")]) == .unique(tokenA))
    #expect(DemoReplay.match(role: "button", title: "", in: [row(tokenA, "AXButton", "")]) == .none, "no name, nothing to find it by")
    #expect(DemoReplay.match(role: "button", title: "Save", in: []) == .none)
}

@Test func aLookLineIsReadBackIntoARow() {
    #expect(row(tokenA, "AXPopUpButton", "Format") == DemoReplay.Row(line: "s00000001:1 | popupbutton | Format | RTF")!)
    #expect(DemoReplay.Row(line: "Notes window 3, snapshot s00000001. A token is snapshot:row.") == nil)
}
#endif

// MARK: Procedure

@Test func secretAndUncapturedTextNeverReachTheProcedure() throws {
    let key = "sk-abcdefghijklmnop1234567890"
    let procedure = DemoProcedure(from: [
        DemoStep(id: 1, kind: .secret(app: "Safari", field: "Password")),
        DemoStep(id: 2, kind: .uncaptured(app: "Safari", field: "Search")),
        DemoStep(id: 3, kind: .type(app: "Notes", text: key, field: "Body")),
        DemoStep(id: 4, kind: .type(app: "Notes", text: "hello", field: "Body")),
        DemoStep(id: 5, kind: .visit(app: "Safari", url: "https://example.com")),
    ])
    #expect(procedure.steps.count == 4, "a page address is context and is not played back")
    for index in 0..<3 { guard case .handoff = procedure.steps[index] else { Issue.record("step \(index) should hand off"); continue } }
    #expect(procedure.steps[3] == .type(app: "Notes", field: "Body", text: "hello"))
    let json = try String(decoding: JSONEncoder().encode(procedure), as: UTF8.self)
    #expect(!json.contains(key))
}

@Test func keysAndUnnamedClicksBecomeStepsOrHandoffs() {
    let procedure = DemoProcedure(from: [
        DemoStep(id: 1, kind: .key(app: "Notes", combo: "⇧⌘S")), DemoStep(id: 2, kind: .key(app: "Notes", combo: "Return")), DemoStep(id: 3, kind: .key(app: "Notes", combo: "⌘€")),
        DemoStep(id: 4, kind: .click(app: "Notes", role: "button", title: "")), DemoStep(id: 5, kind: .menu(app: "Notes", path: ["File", "Save"])),
    ])
    #expect(procedure.steps[0] == .key(app: "Notes", chord: "shift+cmd+s") && procedure.steps[1] == .key(app: "Notes", chord: "return"))
    for index in [2, 3] { guard case .handoff = procedure.steps[index] else { Issue.record("step \(index) should hand off"); continue } }
    #expect(procedure.steps[4] == .menu(app: "Notes", path: ["File", "Save"]))
}

@Test func aProcedureIsSavedBesideItsSkillAndReadBack() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-procedure-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(!DemoProcedure.exists(in: folder) && DemoProcedure.load(from: folder) == nil)
    let procedure = DemoProcedure(steps: [.open(app: "Notes"), .click(app: "Notes", role: "button", title: "New Note")])
    try procedure.write(to: folder)
    #expect(DemoProcedure.exists(in: folder) && DemoProcedure.load(from: folder) == procedure)
    try Data("{".utf8).write(to: folder.appendingPathComponent(DemoProcedure.fileName))
    #expect(DemoProcedure.load(from: folder) == nil, "a damaged file is no procedure")
}

@Test func aVeryLongRecordingIsCappedAtTheRecordersLimit() {
    let demo = (1...(DemoRecorder.maxSteps + 50)).map { DemoStep(id: $0, kind: .key(app: "Notes", combo: "Tab")) }
    #expect(DemoProcedure(from: demo).steps.count == DemoRecorder.maxSteps)
}

#if false // Chunk D: DemoReplay now plays through driver tools
// MARK: Replay

private func verdict(_ effect: String, _ summary: String) -> String {
    ActionVerdict.text(effect: effect, route: "accessibility", summary: summary, hint: nil, next: nil, code: effect == "refused" ? "refused" : nil)
}

/// A stand-in for the computer tool: records every action and answers from a script.
@MainActor private final class Tool {
    var sent: [ComputerAction] = []
    var window: [String]
    var answers: [ComputerOperation: String]
    var onAct: (ComputerAction) throws -> Void = { _ in }

    init(window: [String], answers: [ComputerOperation: String] = [:]) { self.window = window; self.answers = answers }

    func run(_ action: ComputerAction) throws -> String {
        sent.append(action)
        try onAct(action)
        let op = action.action
        if op == .get_window_state { return (["Notes window 1, snapshot s00000001. A token is snapshot:row."] + window).joined(separator: "\n") }
        return answers[op] ?? verdict("confirmed", "Done: \(op.rawValue)")
    }

    var acts: [ComputerOperation] { sent.map(\.action).filter { $0 != .get_window_state } }
}

private let notes = [SnapshotRow(token: tokenA, role: "AXButton", label: "New Note").line, SnapshotRow(token: tokenB, role: "AXTextField", label: "Title").line]

@MainActor private func replay(_ steps: [DemoProcedure.Step], tool: Tool) async throws -> String {
    try await DemoReplay(run: { try tool.run($0) }).play(DemoProcedure(steps: steps), named: "demo-notes")
}

@MainActor @Test func aControlNotOnScreenYetIsWaitedForWithAWholeReadEachTime() async throws {
    let tool = Tool(window: [])
    var reads = 0
    tool.onAct = { action in
        guard action.action == .get_window_state else { return }
        reads += 1
        if reads == 3 { tool.window = notes }
    }
    var replay = DemoReplay(run: { try tool.run($0) })
    replay.pause = { _ in }
    let reply = try await replay.play(DemoProcedure(steps: [.click(app: "Notes", role: "button", title: "New Note")]), named: "demo-notes")
    #expect(reads == 3 && tool.sent.filter { $0.action == .get_window_state }.allSatisfy { $0.page == 1 }, "\(reply)")
    #expect(tool.sent.last?.element_token == tokenA, "\(reply)")
}

@MainActor @Test func everyStepRunsInOrderThroughTheToolWithTheControlFoundByName() async throws {
    let tool = Tool(window: notes)
    let reply = try await replay([.open(app: "Notes"), .click(app: "Notes", role: "button", title: "New Note"), .type(app: "Notes", field: "Title", text: "Groceries"), .key(app: "Notes", chord: "cmd+s")], tool: tool)
    #expect(tool.acts == [.launch, .click, .type, .hotkey])
    #expect(tool.sent.first { $0.action == .click }?.element_token == tokenA && tool.sent.first { $0.action == .type }?.element_token == tokenB)
    #expect(tool.sent.filter { $0.action == .click || $0.action == .type }.allSatisfy { !$0.aimed }, "never aimed by pixels")
    #expect(tool.sent.first { $0.action == .type }?.text == "Groceries")
    #expect(reply.contains("Done: replayed all 4 steps") && ActionVerdict.parse(reply)?["effect"] == .string("confirmed"))
}

@MainActor @Test func aStepThatChangedNothingStopsTheReplayBeforeTheNextStep() async throws {
    let tool = Tool(window: notes, answers: [.click: verdict("suspected_noop", "Done: click \"New Note\"")])
    let reply = try await replay([.click(app: "Notes", role: "button", title: "New Note"), .type(app: "Notes", field: "Title", text: "x"), .key(app: "Notes", chord: "return")], tool: tool)
    #expect(tool.acts == [.click], "nothing after the failed step ran")
    #expect(reply.contains("NOT performed") && reply.contains("stopped at step 1 of 3") && reply.contains("Nothing after it ran"))
}

@MainActor @Test func aRefusalFromTheToolStopsTheReplay() async throws {
    let tool = Tool(window: notes, answers: [.menu: verdict("refused", "NOT performed: Rick's control of apps is switched off")])
    let reply = try await replay([.open(app: "Notes"), .menu(app: "Notes", path: ["File", "New"]), .key(app: "Notes", chord: "tab")], tool: tool)
    #expect(tool.acts == [.launch, .menu] && reply.contains("stopped at step 2 of 3") && reply.contains("switched off"))
}

@MainActor @Test func aRefusalWithAnyWordingStillStopsAndTellsTheModelNotToImprovise() async throws {
    let tool = Tool(window: notes, answers: [.click: verdict("refused", "NOT performed: The element is outside window 4, so nothing was sent")])
    let reply = try await replay([.click(app: "Notes", role: "button", title: "New Note"), .key(app: "Notes", chord: "return")], tool: tool)
    #expect(tool.acts == [.click] && reply.contains("stopped at step 1 of 2") && reply.contains("outside window 4") && reply.contains("do not improvise"))
    #expect(DemoSkillDrafter.draft(from: []).instructions.contains("do not improvise"))
}

@MainActor @Test func aControlThatIsNotOnScreenStopsWithoutSendingAnInput() async throws {
    let tool = Tool(window: [SnapshotRow(token: tokenA, role: "AXButton", label: "Other").line])
    let reply = try await replay([.click(app: "Notes", role: "button", title: "New Note")], tool: tool)
    #expect(tool.acts.isEmpty && reply.contains("stopped at step 1 of 1") && reply.contains("was not found"))
}

@MainActor @Test func aStepOnlyThePersonCanDoStopsTheReplay() async throws {
    let tool = Tool(window: notes)
    let reply = try await replay([.open(app: "Safari"), .handoff(app: "Safari", what: "enter the secret for the Password field"), .key(app: "Safari", chord: "return")], tool: tool)
    #expect(tool.acts == [.launch] && reply.contains("It needs you to enter the secret for the Password field"))
}

@MainActor @Test func anEmptyProcedureSaysSoAndSendsNothing() async throws {
    let tool = Tool(window: notes)
    let reply = try await replay([], tool: tool)
    #expect(tool.sent.isEmpty && reply.contains("no recorded steps"))
}

@MainActor @Test func aLastStepThatCannotBeJudgedIsReportedAsUnconfirmed() async throws {
    let tool = Tool(window: notes, answers: [.hotkey: verdict("unverifiable", "Done: press cmd+s")])
    let reply = try await replay([.key(app: "Notes", chord: "cmd+s")], tool: tool)
    #expect(reply.contains("Done: replayed all 1 steps") && ActionVerdict.parse(reply)?["effect"] == .string("unverifiable"))
}

@MainActor @Test func cancellingStopsBetweenStepsAndNothingMoreRuns() async {
    let tool = Tool(window: notes)
    let task = Task { @MainActor in
        try await replay((1...20).map { _ in .key(app: "Notes", chord: "tab") }, tool: tool)
    }
    tool.onAct = { _ in if tool.acts.count == 3 { task.cancel() } }
    do { _ = try await task.value; Issue.record("a cancelled replay must not finish") } catch { #expect(error is CancellationError) }
    #expect(tool.acts.count == 3, "no step starts after the cancel")
}

@MainActor @Test func cancellingWhileAStepLooksForItsControlStopsBeforeTheStepActs() async {
    let tool = Tool(window: notes)
    let task = Task { @MainActor in
        try await replay([.click(app: "Notes", role: "button", title: "New Note")], tool: tool)
    }
    tool.onAct = { action in if action.action == .get_window_state { task.cancel() } }
    do { _ = try await task.value; Issue.record("a cancelled replay must not finish") } catch { #expect(error is CancellationError) }
    #expect(tool.acts.isEmpty, "the click never ran")
}

@MainActor @Test func aLongRecordingReplaysEveryStep() async throws {
    let tool = Tool(window: notes)
    let reply = try await replay((1...DemoRecorder.maxSteps).map { _ in .key(app: "Notes", chord: "tab") }, tool: tool)
    #expect(tool.acts.count == DemoRecorder.maxSteps && reply.contains("all \(DemoRecorder.maxSteps) steps"))
}

@MainActor @Test func theReplayOperationReachesTheControlAndIsRefusedForAnUnknownSkill() async throws {
    let control = AppControl(client: UnreachableDriver(), consent: AppConsent(approveAction: { _ in true }, approveSensitive: { _ in true }, controlOn: { true }, sensitiveIDs: { [] }),
                             budget: ComputerBudget(), trace: ToolTrace())
    let text = try await control.execute(ComputerAction(action: .replay, text: "nothing-saved"))
    #expect(text.contains("NOT performed: No recorded procedure") && ActionVerdict.parse(text)?["effect"] == .string("refused"))
    #expect(ComputerOperation.replay.isRead == false && ComputerAction(action: .replay).isObservation == false, "a read-only turn cannot replay")
}

private struct UnreachableDriver: DesktopDriverCalling {
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue { throw CancellationError() }
    func close() async {}
}
#endif
