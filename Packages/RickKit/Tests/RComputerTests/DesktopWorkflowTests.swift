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

@Test func guidanceLeavesTheRouteToTheHostAndHasOneRuleForOpeningApps() {
    let text = DesktopWorkflows.guidance
    #expect(!text.contains("foreground"))
    #expect(text.contains("Rick picks the route, never you") && text.contains("use computer launch") && !text.contains("never use apps open"))
    #expect(TurnIntent.appNote.contains("computer launch"))
}

@Test func guidanceCarriesTheBatchAndSafetyRules() {
    let text = DesktopWorkflows.guidance
    for phrase in ["as steps (up to 8", "never by reading an app's or page's source with shell", "never call a move before it", "Never click a link in Mail, Messages or a PDF",
                   "Never place an order, send money or trade", "Passwords, one-time codes and MFA stay with the user", "Partially typed and retry=unsafe mean some input may have landed"] {
        #expect(text.contains(phrase), "\(phrase)")
    }
    #expect(!text.contains("\u{2014}"))
}
