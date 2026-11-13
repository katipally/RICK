import Foundation
import RChat
import Testing
@testable import RComputer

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
        DemoStep(id: 1, kind: .key(app: "Notes", combo: "⇧⌘S")), DemoStep(id: 2, kind: .key(app: "Notes", combo: "Return")), DemoStep(id: 3, kind: .key(app: "Notes", combo: "⌘`")),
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

// MARK: Replay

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
        guard let op = action.operation else { return "" }
        if op == .look { return (["Notes window 1, snapshot s00000001. A token is snapshot:row."] + window).joined(separator: "\n") }
        return answers[op] ?? "Done: \(op.rawValue). effect=verified route=ax delivery=background verified=true retry=unsafe"
    }

    var acts: [ComputerOperation] { sent.compactMap(\.operation).filter { $0 != .look } }
}

private let notes = [SnapshotRow(token: tokenA, role: "AXButton", label: "New Note").line, SnapshotRow(token: tokenB, role: "AXTextField", label: "Title").line]

@MainActor private func replay(_ steps: [DemoProcedure.Step], tool: Tool) async throws -> String {
    try await DemoReplay(run: { try tool.run($0) }).play(DemoProcedure(steps: steps), named: "demo-notes")
}

@MainActor @Test func everyStepRunsInOrderThroughTheToolWithTheControlFoundByName() async throws {
    let tool = Tool(window: notes)
    let reply = try await replay([.open(app: "Notes"), .click(app: "Notes", role: "button", title: "New Note"), .type(app: "Notes", field: "Title", text: "Groceries"), .key(app: "Notes", chord: "cmd+s")], tool: tool)
    #expect(tool.acts == [.launch, .click, .type, .key])
    #expect(tool.sent.first { $0.operation == .click }?.target == tokenA && tool.sent.first { $0.operation == .type }?.target == tokenB)
    #expect(tool.sent.filter { $0.operation == .click || $0.operation == .type }.allSatisfy { !$0.aimed }, "never aimed by pixels")
    #expect(tool.sent.first { $0.operation == .type }?.text == "Groceries")
    #expect(reply.hasPrefix("Done: replayed all 4 steps") && reply.contains("effect=verified"))
}

@MainActor @Test func aStepThatChangedNothingStopsTheReplayBeforeTheNextStep() async throws {
    let tool = Tool(window: notes, answers: [.click: "Done: click \"New Note\". effect=suspected_noop route=cgevent delivery=background verified=false retry=unsafe"])
    let reply = try await replay([.click(app: "Notes", role: "button", title: "New Note"), .type(app: "Notes", field: "Title", text: "x"), .key(app: "Notes", chord: "return")], tool: tool)
    #expect(tool.acts == [.click], "nothing after the failed step ran")
    #expect(reply.hasPrefix("NOT performed") && reply.contains("stopped at step 1 of 3") && reply.contains("Nothing after it ran"))
}

@MainActor @Test func aRefusalFromTheToolStopsTheReplay() async throws {
    let tool = Tool(window: notes, answers: [.menu: "NOT performed: Rick's control of apps is switched off. effect=refused. Next: ask the user."])
    let reply = try await replay([.open(app: "Notes"), .menu(app: "Notes", path: ["File", "New"]), .key(app: "Notes", chord: "tab")], tool: tool)
    #expect(tool.acts == [.launch, .menu] && reply.contains("stopped at step 2 of 3") && reply.contains("switched off"))
}

@MainActor @Test func aRefusalBehindALeadLineStillStopsAndTellsTheModelNotToImprovise() async throws {
    let tool = Tool(window: notes, answers: [.click: "WARNING: the app came to the front.\nNOT performed: The element is outside window 4, so nothing was sent. effect=refused. Next: look again."])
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
    let tool = Tool(window: notes, answers: [.key: "Done: press cmd+s. effect=unverified route=cgevent delivery=background verified=unknown retry=unsafe"])
    let reply = try await replay([.key(app: "Notes", chord: "cmd+s")], tool: tool)
    #expect(reply.hasPrefix("Done: replayed all 1 steps") && reply.contains("effect=unverified"))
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
    tool.onAct = { action in if action.operation == .look { task.cancel() } }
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
    let text = try await control.execute(ComputerAction(operation: .replay, target: "nothing-saved"))
    #expect(text.hasPrefix("NOT performed: No recorded procedure") && text.contains("effect=refused"))
    #expect(ComputerOperation.replay.isRead == false && ComputerAction(operation: .replay).isObservation == false, "a read-only turn cannot replay")
}

private struct UnreachableDriver: DesktopDriverCalling {
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue { throw CancellationError() }
    func close() async {}
}
