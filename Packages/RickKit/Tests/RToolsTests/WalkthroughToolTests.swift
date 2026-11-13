import Foundation
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct WalkthroughToolTests {
    private func tool(_ h: Harness) throws -> WalkthroughTool {
        try #require(RickTools.walkthrough(approver: h.approver, trace: h.trace).first as? WalkthroughTool)
    }

    @Test func anyInputActionIsRefusedAndNothingIsAsked() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let walkthrough = try tool(h)
        for action in ["click", "type", "press", "scroll", "act"] {
            do {
                let reply = try await walkthrough.call(arguments: WalkthroughArguments(action: action, steps: nil))
                #expect(reply.contains("never clicks"), "\(action)")
            } catch {
                #expect("\(error)".contains("never clicks"), "\(action)")
            }
        }
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func aStepWithoutAnExpectationIsRejected() throws {
        let bad = WalkthroughStepArguments(instruction: "Click it.", app: "Notes", role: "button", title: "Share", expect: "click", expectTitle: nil, expectText: nil)
        #expect(throws: (any Error).self) { try WalkthroughTool.step(bad) }
        let good = WalkthroughStepArguments(instruction: "Click it.", app: "Notes", role: "button", title: "Share", expect: "appears", expectTitle: nil, expectText: nil)
        #expect(try WalkthroughTool.step(good).expect.condition == .appears)
    }
}
