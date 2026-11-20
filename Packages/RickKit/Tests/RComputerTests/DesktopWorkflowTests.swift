import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RComputer
@testable import RMCP

@Test func builtInWorkflowsRemainReadableWithoutInstallingFiles() async throws {
    let root = URL(fileURLWithPath: "/tmp/rick-workflow-\(UUID().uuidString)")
    let library = SkillLibrary(directory: root, builtins: DesktopWorkflows.skills)
    let catalog = try await library.list()
    #expect(catalog.count == 4)
    for skill in catalog {
        #expect(try await library.read(name: skill.name) == skill.instructions)
        #expect(skill.directory == nil && skill.mcp.isEmpty)
    }
    do { _ = try await library.read(name: "enter-text", relativePath: "../../secret"); Issue.record("References must be rejected") }
    catch { #expect(error.localizedDescription.contains("no text references")) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
}

@Test @MainActor func readingWorkflowDoesNotUnlockCheckpointOrInvalidateEvidence() async throws {
    let library = SkillLibrary(directory: URL(fileURLWithPath: "/tmp/rick-absent-\(UUID().uuidString)"), builtins: DesktopWorkflows.skills)
    let meter = WorkerToolBudget(limit: 12)
    meter.requiresObservation = true
    let epoch = meter.evidenceEpoch
    let tool = WorkerTool(base: SkillReadTool(library: library, enabled: ["enter-text"]), budget: meter)
    let result = try await tool.call(arguments: .init(name: "enter-text", path: "SKILL.md"))
    #expect(result.contains("Never press Return"))
    #expect(meter.requiresObservation)
    #expect(meter.evidenceEpoch == epoch && meter.calls == 0, "a read is free")
    do { _ = try await tool.call(arguments: .init(name: "move-items", path: "SKILL.md")); Issue.record("Disabled skill must refuse") }
    catch { #expect(error.localizedDescription.contains("disabled")) }
}

@Test func explicitDraftPolicyMatchesWholeRequestPhrases() {
    #expect(DesktopRequestPolicy.requiresReadOnly("Show the draft here only; do not change the fixture."))
    #expect(DesktopRequestPolicy.requiresReadOnly("READ ONLY: summarize the page"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("Type hi into Fixture input. Leave it unsent and do not click Apply."))
    #expect(DesktopRequestPolicy.requiresReadOnly("Don't change anything on my calendar, just tell me the weather"))
    #expect(DesktopRequestPolicy.requiresReadOnly("Don’t change anything"))
    #expect(DesktopRequestPolicy.requiresReadOnly("Read-only: check my files"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("Move it but don't change the name"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("Make report.txt read only"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("What is the weather in Paris?"))
}

@Test func aReadOnlyTurnMayNavigateButNeverEdit() {
    let pane = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    #expect(ComputerAction(action: .launch, app: "System Settings", urls: [pane]).navigates)
    #expect(ComputerAction(action: .launch, app: "Safari", urls: ["https://example.com", "/tmp/a.txt"]).navigates)
    #expect(ComputerAction(action: .launch, app: "com.apple.systempreferences").navigates)
    #expect(!ComputerAction(action: .launch, app: "Safari", urls: ["shortcuts://run-shortcut?name=x"]).navigates)
    #expect(!ComputerAction(action: .launch, app: "Terminal", args: ["-e", "rm"]).navigates)
    #expect(ComputerAction(action: .window, app: "Notes", text: " Raise ").navigates && !ComputerAction(action: .window, app: "Notes", text: "close").navigates)
    #expect(ComputerAction(action: .scroll, app: "Notes", text: "down").navigates && !ComputerAction(action: .scroll, app: "Notes", element_token: "s1:4", text: "up").navigates)
    for edit in [ComputerOperation.click, .type, .set_value, .press_key, .hotkey, .menu, .drag, .quit, .replay] {
        #expect(!ComputerAction(action: edit, app: "Notes", element_token: "s1:4", text: "x").navigates, "\(edit)")
    }
    #expect(!ComputerAction(action: .launch, app: "Notes", steps: [ComputerStep(action: .click)]).navigates)
}

@Test @MainActor func theReadOnlyComputerRefusesEditsAndLetsNavigationThrough() async {
    let tool = ReadOnlyComputerTool(control: { throw CancellationError() })
    for edit in [ComputerAction(action: .click, app: "System Settings", element_token: "s1:2"), ComputerAction(action: .type, app: "Notes", text: "x"), ComputerAction(action: .menu, app: "Notes", text: "Edit > Delete")] {
        let output = try? await tool.call(arguments: edit)
        #expect(output?.text.contains("read_only_boundary") == true)
    }
    do {
        _ = try await tool.call(arguments: ComputerAction(action: .launch, app: "System Settings", urls: ["x-apple.systempreferences:com.apple.Battery-Settings.extension"]))
        Issue.record("navigation must reach the control")
    } catch { #expect(error is CancellationError) }
}

@Test func aReadOnlyPhraseStillMakesTheWholeTurnReadOnlyWhenItAlsoNamesWhereToGo() {
    #expect(DesktopRequestPolicy.requiresReadOnly("Don't change anything, open System Settings to Battery"))
}

@Test func theWorkerGuidanceIsShortNamesOnlyToolsTheWorkerHasAndLeavesTheRungToTheModelsRequest() {
    let text = DesktopWorkflows.workerGuidance
    #expect(text.contains("get_window_state") && text.contains("window_dom") && text.contains("Rick takes the mouse and keyboard") && !text.contains("delivery_mode"))
    for gone in ["App CLI", "screen_context", "resolve", "update_plan", "desktop_worker", "steps (up to 8", "Privacy & Security"] { #expect(!text.contains(gone), "\(gone)") }
    #expect(text.count < 1_000 && !text.contains("\u{2014}") && text.contains("new means File > New (Cmd-N), never a restored or foreign window"))
    #expect(TurnIntent.appNote.contains("computer launch"))
}

@Test func teachingRequestsAreMatchedAsWholeWordsAnywhereInTheRequest() {
    #expect(DesktopRequestPolicy.wantsWalkthrough("How do I add a contact?"))
    #expect(DesktopRequestPolicy.wantsWalkthrough("Hey Rick, show me how to export this"))
    #expect(!DesktopRequestPolicy.wantsWalkthrough("Add a contact named Ana"))
    #expect(!DesktopRequestPolicy.wantsWalkthrough("somehow tomorrow"))
}

@Test func theWorkerGuidanceTellsTheModelToFollowTheHintOfARefusalSilently() {
    #expect(DesktopWorkflows.workerGuidance.contains("NOT performed means nothing was sent; follow its hint silently"))
    let refusal = AppControl.render(SoftFailure("The computer driver exited. No action was retried."))
    #expect(refusal.contains("Next: "), "the label the guidance names is the one results carry")
}

@Test func theComputerMethodIsOneConstantThatOpensWithItsMarkerAndHoldsTheSkill() {
    let note = DesktopWorkflows.methodNote
    #expect(note.hasPrefix(DesktopWorkflows.methodHeader + "\n") && note.hasSuffix(DesktopWorkflows.usingTheComputer.instructions))
    #expect(DesktopWorkflows.skills.first == DesktopWorkflows.usingTheComputer)
    #expect(!note.contains("\u{2014}") && note.components(separatedBy: DesktopWorkflows.methodHeader).count == 2)
}

@Test func theComputerSkillTeachesBlockEditorsAndStopsAfterTwoIdenticalFailures() {
    let text = DesktopWorkflows.usingTheComputer.instructions
    for line in ["Block and rich editors", "press Return or Down, and read to confirm the caret is in the first block", "add one block at a time", "real keys", "report what it actually shows", "never call it done", "Read the window after each block", "do it in that app. Write a file directly only when the user only needs the file; then check it renders, including accented text.", "Failure ladder", "The same failure twice: change approach", "Every route failed: report what is done and what is left", "A real newline presses Return; a backslash-n is typed literally", "not run", "Blockers first", "real tab order", "wait is a batch step: never call it alone between acts you could batch", "hotkey, wait, type, Return", "Make something new with File > New (cmd+n); never adopt a window the app restored or you did not create", "never edit or save over the user's documents unless asked", "in the Save sheet set the name, press cmd+shift+g, type the folder path, Return, then Save; then confirm the file exists", "pinned progress ledger", "never assume insertion order", "[i/N]"] { #expect(text.contains(line), "\(line)") }
    #expect(!text.contains("Notion") && !text.contains("capture_after") && !text.contains("act in bulk"))
    let words = text.split(whereSeparator: \.isWhitespace).count
    #expect((150...760).contains(words), "\(words) words")
}
