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
    let meter = WorkerToolBudget(limit: 12)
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
    for text in [DesktopWorkflows.guidance, DesktopWorkflows.guidanceTrimmed] {
        #expect(!text.contains("foreground"))
        #expect(text.contains("Rick picks the route") && text.contains("background_unavailable"))
    }
    #expect(DesktopWorkflows.guidance.contains("launch if the app is not running"))
    #expect(TurnIntent.appNote.contains("computer launch"))
}

@Test func guidanceCarriesTheBatchAndSafetyRules() {
    let text = DesktopWorkflows.guidance
    for phrase in ["steps (up to 8", "never by reading source with shell", "Rick does not click links in Mail, Messages or a PDF",
                   "Never send money or trade", "passwords, MFA, passkeys, CAPTCHA, payment details", "retry=unsafe mean some input may have landed", "update_plan", "desktop_worker"] {
        #expect(text.contains(phrase), "\(phrase)")
    }
    #expect(!text.contains("\u{2014}") && !DesktopWorkflows.guidanceTrimmed.contains("\u{2014}"))
}

@Test func guidanceTellsWhichCardsTheHostShowsAndAllowsOneStepGoalsWithoutAPlan() {
    for text in [DesktopWorkflows.guidance, DesktopWorkflows.guidanceTrimmed] {
        #expect(text.contains("declined or unanswered card is final"))
        #expect(text.contains("Privacy & Security") && !text.contains("send, delete, buy"))
    }
    #expect(DesktopWorkflows.guidance.contains("needs neither") && DesktopWorkflows.guidance.contains("sent with update_plan and the first read"))
    #expect(DesktopWorkflows.guidanceTrimmed.contains("sent with resolve and the first read"))
}

@Test func theWorkflowsAdmitTheWorkerBlocksUntilDone() {
    #expect(!DesktopWorkflows.guidance.contains("can run in the background") && DesktopWorkflows.guidance.contains("blocks until done"))
}

@Test func guidancePicksTheTrimmedVariantBelowTheExtendedWindow() {
    #expect(DesktopWorkflows.guidance(contextTokens: 8_000) == DesktopWorkflows.guidanceTrimmed)
    #expect(DesktopWorkflows.guidance(contextTokens: SystemPrompt.planningFrom) == DesktopWorkflows.guidance)
    #expect(DesktopWorkflows.guidance.split(whereSeparator: \.isWhitespace).count <= 1025 && DesktopWorkflows.guidanceTrimmed.split(whereSeparator: \.isWhitespace).count <= 310)
}

@Test func theWorkerGuidanceNamesOnlyToolsTheWorkerHasAndTypeIsOneLine() {
    for tokens in [8_000, SystemPrompt.planningFrom] {
        let worker = DesktopWorkflows.guidance(contextTokens: tokens, worker: true)
        #expect(!worker.contains("App CLI") && !worker.contains("(app tool)") && worker.contains("screen_context") && !worker.contains("desktop_worker"))
        #expect(worker.components(separatedBy: "AppleScript").count <= 2)
        #expect(!DesktopWorkflows.guidance(contextTokens: tokens).contains("presses Return") && DesktopWorkflows.guidance(contextTokens: tokens).contains("multi-line"))
    }
}

@Test func teachingRequestsAreMatchedAsWholeWordsAnywhereInTheRequest() {
    #expect(DesktopRequestPolicy.wantsWalkthrough("How do I add a contact?"))
    #expect(DesktopRequestPolicy.wantsWalkthrough("Hey Rick, show me how to export this"))
    #expect(!DesktopRequestPolicy.wantsWalkthrough("Add a contact named Ana"))
    #expect(!DesktopRequestPolicy.wantsWalkthrough("somehow tomorrow"))
}

@Test func theNextStepOfAResultIsFramedAsTheAppsInstructionSoTheModelDoesNotEchoItToTheUser() {
    for text in [DesktopWorkflows.guidance, DesktopWorkflows.guidanceTrimmed] {
        #expect(text.contains(#""Next:""#) && text.contains("never quote it to the user"))
        #expect(!text.contains("Next line"), "naming the hint a line invites \"Following the Next line, I'll ...\" in the reply")
    }
    let refusal = AppControl.render(SoftFailure("The computer driver exited. No action was retried."))
    #expect(refusal.contains("Next: ") && DesktopWorkflows.guidance.contains(#"after "Next:""#), "the label the guidance names is the one results carry")
}
