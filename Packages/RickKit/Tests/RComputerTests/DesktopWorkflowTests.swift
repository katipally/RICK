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
    let pane = JSONValue.string("x-apple.systempreferences:com.apple.Battery-Settings.extension")
    #expect(DriverToolNames.navigates("launch_app", ["name": .string("System Settings"), "urls": .array([pane])]))
    #expect(DriverToolNames.navigates("launch_app", ["name": .string("Safari"), "urls": .array([.string("https://example.com"), .string("/tmp/a.txt")])]))
    #expect(DriverToolNames.navigates("launch_app", ["bundle_id": .string("com.apple.systempreferences")]))
    #expect(!DriverToolNames.navigates("launch_app", ["name": .string("Safari"), "urls": .array([.string("shortcuts://run-shortcut?name=x")])]))
    #expect(!DriverToolNames.navigates("launch_app", ["name": .string("Terminal"), "additional_arguments": .array([.string("-e"), .string("rm")])]))
    #expect(DriverToolNames.navigates("bring_to_front", ["pid": .number(1)]) && DriverToolNames.navigates("scroll", ["direction": .string("down")]))
    for edit in ["click", "double_click", "type_text", "set_value", "press_key", "hotkey", "invoke_menu", "drag", "set_window_frame", "run_steps"] {
        #expect(!DriverToolNames.navigates(edit, ["pid": .number(1), "element_token": .string("s0000002a:4")]), "\(edit)")
    }
}

@Test func aReadOnlyPhraseStillMakesTheWholeTurnReadOnlyWhenItAlsoNamesWhereToGo() {
    #expect(DesktopRequestPolicy.requiresReadOnly("Don't change anything, open System Settings to Battery"))
}

@Test func theWorkerGuidanceIsShortNamesOnlyToolsTheWorkerHasAndLeavesTheRungToTheModelsRequest() {
    let text = DesktopWorkflows.workerGuidance
    #expect(text.contains("get_window_state") && text.contains("run_steps") && text.contains("verify_state") && !text.contains("delivery_mode"))
    for gone in ["App CLI", "screen_context", "window_dom", "Rick takes the mouse and keyboard", "update_plan", "desktop_worker", "Privacy & Security"] { #expect(!text.contains(gone), "\(gone)") }
    #expect(text.count < 1_400 && !text.contains("\u{2014}") && text.contains("new means File > New (Cmd-N), never a restored or foreign window"))
    #expect(TurnIntent.appNote.contains("launch_app"))
}

@Test func teachingRequestsAreMatchedAsWholeWordsAnywhereInTheRequest() {
    #expect(DesktopRequestPolicy.wantsWalkthrough("How do I add a contact?"))
    #expect(DesktopRequestPolicy.wantsWalkthrough("Hey Rick, show me how to export this"))
    #expect(!DesktopRequestPolicy.wantsWalkthrough("Add a contact named Ana"))
    #expect(!DesktopRequestPolicy.wantsWalkthrough("somehow tomorrow"))
}

@Test func theWorkerGuidanceTellsTheModelToFollowTheHintOfARefusalSilently() {
    #expect(DesktopWorkflows.workerGuidance.contains("A refusal carries a hint: follow it silently"))
}

@Test func theComputerMethodIsOneConstantThatOpensWithItsMarkerAndHoldsTheSkill() {
    let note = DesktopWorkflows.methodNote
    #expect(note.hasPrefix(DesktopWorkflows.methodHeader + "\n") && note.hasSuffix(DesktopWorkflows.usingTheComputer.instructions))
    #expect(DesktopWorkflows.skills.first == DesktopWorkflows.usingTheComputer)
    #expect(!note.contains("\u{2014}") && note.components(separatedBy: DesktopWorkflows.methodHeader).count == 2)
}

@Test func theComputerSkillTeachesBlockEditorsAndStopsAfterTwoIdenticalFailures() {
    let text = DesktopWorkflows.usingTheComputer.instructions
    for line in ["Block and rich editors", "press Return or Down, and read to confirm the caret is in the first block", "add one block at a time", "real keys", "report what it actually shows", "never call it done", "Read the window after each block", "do it in that app. Write a file directly only when the user only needs the file; then check it renders, including accented text.", "Failure ladder", "The same failure twice: change approach", "Every route failed: report what is done and what is left", "A real newline in type_text presses Return; a backslash-n is typed literally", "Blockers first", "real tab order", "Act through run_steps with observe", "never take the first window without checking it", "Make something new with File > New (cmd+n); never adopt a window the app restored or you did not create", "never edit or save over the user's documents unless asked", "in the Save sheet set the name, press cmd+shift+g, type the folder path, Return, then Save; then confirm the file exists", "pinned progress ledger", "never assume insertion order", "unknown is not success"] { #expect(text.contains(line), "\(line)") }
    #expect(!text.contains("Notion") && !text.contains("capture_after") && !text.contains("act in bulk"))
    let words = text.split(whereSeparator: \.isWhitespace).count
    #expect((150...760).contains(words), "\(words) words")
}
