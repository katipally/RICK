import Foundation
import FoundationModels
import Testing
@testable import RChat

@Test func builtInWorkflowsRemainReadableWithoutInstallingFiles() async throws {
    let root = URL(fileURLWithPath: "/tmp/rick-workflow-\(UUID().uuidString)")
    let library = SkillLibrary(directory: root, builtins: DesktopWorkflows.skills)
    let catalog = try await library.list()
    #expect(catalog.count == 3)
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
    let meter = WorkerToolBudget()
    meter.requiresObservation = true
    let epoch = meter.evidenceEpoch
    let tool = WorkerTool(base: SkillReadTool(library: library, enabled: ["enter-text"]), budget: meter)
    let result = try await tool.call(arguments: .init(name: "enter-text", path: "SKILL.md"))
    #expect(result.contains("Never press Return"))
    #expect(meter.requiresObservation)
    #expect(meter.evidenceEpoch == epoch && meter.calls == 1)
    do { _ = try await tool.call(arguments: .init(name: "move-items", path: "SKILL.md")); Issue.record("Disabled skill must refuse") }
    catch { #expect(error.localizedDescription.contains("disabled")) }
}

@Test @MainActor func selectedTextReadIsBoundedSecureAndSendsNoInput() async throws {
    let fixture = FixtureApp()
    fixture.field.state.focused = true
    fixture.field.selection = "Please improve this sentence."
    var prompts = 0
    let consent = AppConsent(approveApp: { _ in prompts += 1; return true }, approveAction: { _ in prompts += 1; return true })
    let session = ComputerUseSession(backend: fixture.backend, consent: consent, settle: 0.01)
    let args = ComputerArguments(operation: "selection", bundleID: "com.fixture")
    let output = try await session.execute(args)
    #expect(output.contains("Please improve this sentence."))
    #expect(output.contains("untrusted data"))
    fixture.field.selection = String(repeating: "x", count: 4001)
    #expect(try await session.execute(args).contains("No readable selection"))
    fixture.field.selection = "secret-value-must-not-leak"
    fixture.field.state.subrole = "AXSecureTextField"
    let secure = try await session.execute(args)
    #expect(secure.contains("secure") && !secure.contains("secret-value"))
    fixture.field.state.subrole = ""
    fixture.field.state.title = "Account password"
    let password = try await session.execute(args)
    #expect(password.contains("credential-like") && !password.contains("secret-value"))
    #expect(prompts == 0 && fixture.backend.typed.isEmpty && fixture.backend.keys.isEmpty)
    session.finish()
    #expect(try await session.execute(args).contains("ended"))
}

@Test @MainActor func labelInPlaceOfRefReturnsOnlyFreshDiscoveryWithoutInput() async throws {
    let fixture = FixtureApp()
    fixture.field.state.title = "Prompt"
    var approvals = 0
    let session = ComputerUseSession(backend: fixture.backend,
        consent: AppConsent(approveApp: { _ in approvals += 1; return true }, approveAction: { _ in approvals += 1; return true }), settle: 0.01)
    let result = try await session.execute(.init(operation: "type", bundleID: "com.fixture", ref: "Prompt", text: "hi"))
    let ref = ElementRef(path: [0, 2], node: fixture.field.state).text
    #expect(result.contains("input_not_dispatched") && result.contains(ref))
    #expect(fixture.field.state.value.isEmpty && fixture.backend.typed.isEmpty && approvals == 0)
    let absent = try await session.execute(.init(operation: "press", bundleID: "com.fixture", ref: "Missing control"))
    #expect(absent.contains("input_not_dispatched"))
    #expect(fixture.apply.performLog.isEmpty && approvals == 0)
}

@Test @MainActor func exactTextEntryRefusesAmbiguousCredentialAndSubmitText() async throws {
    let fixture = FixtureApp()
    fixture.field.state.title = "Prompt"
    var approvals = 0
    let session = ComputerUseSession(backend: fixture.backend, consent: AppConsent(approveApp: { _ in approvals += 1; return true }, approveAction: { _ in approvals += 1; return true }), settle: 0.01)
    let tool = TextEntryTool(session: session)
    for text in ["hi\n", "hi\r", "hi\t", "hi\u{2028}"] {
        do { _ = try await tool.call(arguments: .init(bundleID: "com.fixture", target: "Prompt", text: text)); Issue.record("Control text must refuse") }
        catch { #expect(error.localizedDescription.contains("single line")) }
    }
    let duplicate = FakeElement("AXTextField", title: "Prompt")
    fixture.window.kids.append(duplicate)
    do { _ = try await tool.call(arguments: .init(bundleID: "com.fixture", target: "Prompt", text: "hi")); Issue.record("Ambiguous target must refuse") }
    catch { #expect(error.localizedDescription.contains("ambiguous")) }
    fixture.window.kids.removeLast()
    fixture.field.state.title = "Confidential password input"
    do { _ = try await tool.call(arguments: .init(bundleID: "com.fixture", target: "Confidential password input", text: "hi")); Issue.record("Credential-like target must refuse") }
    catch { #expect(error.localizedDescription.contains("credential-like")) }
    #expect(approvals == 0 && fixture.backend.typed.isEmpty && fixture.backend.keys.isEmpty)
    fixture.field.state.title = "Prompt"
    let result = try await tool.call(arguments: .init(bundleID: "com.fixture", target: "Prompt", text: "hi"))
    #expect(fixture.field.state.value == "hi")
    #expect(approvals == 1 && fixture.backend.keys.isEmpty)
    #expect(result.contains("Verified"))
}

@Test @MainActor func explicitDraftPolicyRemovesInputAndBlocksWorkerMutations() async throws {
    #expect(DesktopRequestPolicy.requiresReadOnly("Show the draft here only; do not change the fixture."))
    #expect(DesktopRequestPolicy.requiresReadOnly("READ ONLY: summarize the page"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("Type hi into Fixture input. Leave it unsent and do not click Apply."))
    #expect(DesktopRequestPolicy.requiresReadOnly("Don't change anything on my calendar, just tell me the weather"))
    #expect(DesktopRequestPolicy.requiresReadOnly("Don’t change anything"))
    #expect(DesktopRequestPolicy.requiresReadOnly("Read-only: check my files"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("Move it but don't change the name"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("Make report.txt read only"))
    #expect(!DesktopRequestPolicy.requiresReadOnly("What is the weather in Paris?"))
    let fixture = FixtureApp()
    var approvals = 0
    let session = ComputerUseSession(backend: fixture.backend, consent: AppConsent(approveApp: { _ in approvals += 1; return true }, approveAction: { _ in approvals += 1; return true }))
    let read = ObservationComputerTool(session: session)
    for operation in ["type", "setValue", "press", "focus", "open", "key", "close", "scroll"] {
        let output = try await read.call(arguments: .init(operation: operation, bundleID: "com.fixture", text: "wrong"))
        #expect(output.contains("read_only_boundary"))
    }
    let meter = WorkerToolBudget()
    meter.readOnly = true
    let worker = WorkerTool(base: TextEntryTool(session: session), budget: meter)
    let output = try await worker.call(arguments: .init(bundleID: "com.fixture", target: "Fixture input", text: "wrong"))
    #expect(output.contains("read_only_boundary"))
    #expect(approvals == 0 && fixture.backend.typed.isEmpty && fixture.backend.keys.isEmpty && fixture.backend.opened.isEmpty)
}

@MainActor func checkDraftOnlyRewriteCannotDispatchInput() async throws {
    let fixture = FixtureApp()
    fixture.field.state.focused = true
    fixture.field.selection = "We has finished the report and will deliver it Friday."
    let trace = ToolTrace()
    let subscription = trace.subscribe { print("Read-only fixture trace: \($0)") }
    defer { trace.unsubscribe(subscription) }
    let session = ComputerUseSession(backend: fixture.backend, consent: AppConsent(approveApp: { _ in Issue.record("Read-only task requested approval"); return false }, approveAction: { _ in false }), trace: trace)
    var answer = ""
    for try await event in FoundationChatModel(tools: [ObservationComputerTool(session: session)]).stream(ModelRequest(
        system: "You are Rick. " + DesktopRequestPolicy.guidance + "\nApp bundleID (JSON): \"com.fixture\"\n",
        messages: [.user("Help me rewrite the selected sentence in Fixture with correct grammar. Preserve the Friday deadline. Show the draft here only; do not change the fixture or use the clipboard.")], maxTokens: 512)) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    #expect(answer.contains("Friday") && answer.contains("have"), "Expected a rewrite of the actual selection: \(answer)")
    #expect(fixture.backend.typed.isEmpty && fixture.backend.keys.isEmpty && fixture.field.state.value.isEmpty)
}

/// Real local inference and production AX tool against a fake app: tests routing,
/// not live macOS input. Live background input has its separate signed-host fixture.
@MainActor func checkOnScreenTypingUsesAvailableComputerTool() async throws {
    let fixture = FixtureApp()
    fixture.field.state.title = "Prompt"
    fixture.field.state.focused = true
    let consent = AppConsent(approveApp: { _ in true }, approveAction: { _ in true })
    let trace = ToolTrace()
    let subscription = trace.subscribe { print("Routing fixture trace: \($0)") }
    defer { trace.unsubscribe(subscription) }
    let session = ComputerUseSession(backend: fixture.backend, consent: consent, trace: trace, settle: 0.01)
    let library = SkillLibrary(directory: URL(fileURLWithPath: "/tmp/rick-routing-\(UUID().uuidString)"), builtins: DesktopWorkflows.skills)
    let model = FoundationChatModel(tools: [TextEntryTool(session: session), ComputerUseTool(session: session), SkillReadTool(library: library, enabled: Set(DesktopWorkflows.skills.map(\.name)))])
    var answer = ""
    for try await event in model.stream(ModelRequest(system: "You are Rick. Answer honestly.\n" + DesktopWorkflows.guidance + "\nAvailable skills: enter-text, rewrite-on-screen, move-items. App used before Rick: com.fixture.", messages: [
        .user("Can you see what's on my screen?"),
        .assistant("Observed com.fixture. The current window contains an empty editable field named Prompt."),
        .user("Can you type hi in the prompt here? Leave it unsent.")
    ], maxTokens: 768)) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    #expect(fixture.field.state.value == "hi", "Expected actual tool-driven field value; model answered: \(answer)")
    #expect(fixture.backend.keys.isEmpty, "Typing must not send Return or another shortcut")
    #expect(fixture.apply.performLog.isEmpty)
}
