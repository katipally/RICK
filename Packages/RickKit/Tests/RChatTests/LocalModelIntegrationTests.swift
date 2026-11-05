import Foundation
import Testing

// The local model is a shared OS service. Parallel cold-start inference can
// temporarily return a zero context size, unrelated to the behavior under test.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
struct LocalModelIntegrationTests {
    @Test func realAppleLocalGeneration() async throws { try await checkAppleLocalGeneration() }
}
