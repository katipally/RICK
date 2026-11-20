import Foundation
import Testing

// The local model is a shared OS service. Parallel cold-start inference can
// temporarily return a zero context size, unrelated to the behavior under test.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
struct LocalModelIntegrationTests {
    @Test func normalChatLeavesComputerSkillUnused() async throws { try await checkNormalChatLeavesComputerSkillUnused() }
#if false
    @Test @MainActor func localModelUsesMCPBridge() async throws { try await checkLocalModelUsesMCPBridge() }
#endif
    @Test @MainActor func localModelUsesDirectMCPTool() async throws { try await checkLocalModelUsesDirectMCPTool() }
    @Test func computerSkillSupportsNestedLocalInference() async throws { try await checkComputerSkillSupportsNestedLocalInference() }
}
