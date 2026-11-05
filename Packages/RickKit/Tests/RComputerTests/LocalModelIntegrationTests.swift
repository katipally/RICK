import Foundation
import Testing

// The local model is a shared OS service. Parallel cold-start inference can
// temporarily return a zero context size, unrelated to the behavior under test.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
struct LocalModelIntegrationTests {
    @Test func realAppleTaskCompletionReview() async throws { try await checkAppleTaskCompletionReview() }
    @Test func realAppleBrowserAndVisualCompletionReview() async throws { try await checkAppleBrowserAndVisualCompletionReview() }
    @Test func realAppleLocalToolCalling() async throws { try await checkAppleLocalToolCalling() }
}
