import Foundation
import Testing

// The local model is a shared OS service. Parallel cold-start inference can
// temporarily return a zero context size, unrelated to the behavior under test.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
struct LocalModelIntegrationTests {
    @Test @MainActor func onScreenTypingUsesAvailableComputerTool() async throws { try await checkOnScreenTypingUsesAvailableComputerTool() }
    @Test @MainActor func draftOnlyRewriteCannotDispatchInput() async throws { try await checkDraftOnlyRewriteCannotDispatchInput() }
    @Test func realAppleTaskCompletionReview() async throws { try await checkAppleTaskCompletionReview() }
    @Test func realAppleBrowserAndVisualCompletionReview() async throws { try await checkAppleBrowserAndVisualCompletionReview() }
    @Test func realAppleLocalGeneration() async throws { try await checkAppleLocalGeneration() }
    @Test func realAppleLocalToolCalling() async throws { try await checkAppleLocalToolCalling() }
    @Test func normalChatLeavesComputerSkillUnused() async throws { try await checkNormalChatLeavesComputerSkillUnused() }
    @Test @MainActor func localModelUsesMCPBridge() async throws { try await checkLocalModelUsesMCPBridge() }
    @Test @MainActor func localModelUsesDirectMCPTool() async throws { try await checkLocalModelUsesDirectMCPTool() }
    @Test func computerSkillSupportsNestedLocalInference() async throws { try await checkComputerSkillSupportsNestedLocalInference() }
    @Test @MainActor func realAppleDesktopDecisionSeesScreenshot() async throws {
        try await checkAppleDesktopDecisionSeesScreenshot()
    }
}
