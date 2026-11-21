import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RComputer

/// In the driver suite because each of these runs a fake driver, and that suite runs one test at a time.
extension CuaDriverHostTests {
    private static let state = "{}"
    private static let verify = #"{"pid":1,"expect":[{"element":{"selector":{"role":"AXTextField"},"value_equals":"Ready"}}]}"#
    private static let held = TaskVerificationReceipt(bundleID: "fixture.app", target: "Status", role: "AXTextField", attribute: "value", expected: "Ready", actual: "Ready", satisfied: true, observedAt: .now)

    @Test @MainActor func aReadThatCannotBeMadeRecoversWithoutEvidenceOrUnlockingInputButDenialCannot() async throws {
        let budget = WorkerToolBudget(limit: 12)
        budget.record(Self.held)
        budget.requiresObservation = true
        func read(failing error: any Error) throws -> WorkerTool<CuaTool> {
            WorkerTool(base: try #require(try CuaToolCatalog.bundled.tools(named: ["get_window_state"], session: "s", gate: { _, _ in throw error }).first), budget: budget)
        }
        let result = try await read(failing: SoftFailure("No app is selected")).call(arguments: GeneratedContent(json: Self.state))
        #expect(result.text.contains("Read unavailable") && result.text.contains("no completion evidence"))
        #expect(budget.requiresObservation && budget.freshEvidence().isEmpty)
        do { _ = try await read(failing: ChatError.declined("Access declined")).call(arguments: GeneratedContent(json: Self.state)); Issue.record("Denial cannot become a retry hint") }
        catch { #expect(error is ChatError) }
    }

    @Test @MainActor func aFailedDriverReadCannotUnlockRecoveryButASuccessfulOneCan() async throws {
        let budget = WorkerToolBudget(limit: 12)
        budget.requiresObservation = true
        try await withFakeDriver(reply: #"{"content":[{"type":"text","text":"no window"}],"isError":true,"structuredContent":{"code":"window_id_not_found"}}"#) { host in
            let read = WorkerTool(base: try #require(try CuaToolCatalog.bundled.tools(named: ["get_window_state"], session: "s", host: host).first), budget: budget)
            _ = try await read.call(arguments: GeneratedContent(json: Self.state))
            #expect(budget.requiresObservation)
            do { try await budget.before("click", observation: false); Issue.record("Input must wait for a read that worked") }
            catch { #expect(error.localizedDescription.contains("Read current")) }
        }
        try await withFakeDriver { host in
            let read = WorkerTool(base: try #require(try CuaToolCatalog.bundled.tools(named: ["get_window_state"], session: "s", host: host).first), budget: budget)
            _ = try await read.call(arguments: GeneratedContent(json: Self.state))
            #expect(!budget.requiresObservation)
        }
    }

    @Test @MainActor func aVerifyStateThatHeldIsEvidenceAndAnyInputAfterItEndsIt() async throws {
        let budget = WorkerToolBudget(limit: 12)
        budget.requiresObservation = true
        try await withFakeDriver(reply: #"{"content":[],"structuredContent":{"status":"satisfied","summary":"Status reads Ready"}}"#) { host in
            let tools = try CuaToolCatalog.bundled.tools(named: ["verify_state", "click"], session: "s", host: host)
            let verify = WorkerTool(base: try #require(tools.first { $0.name == "verify_state" }), budget: budget)
            let click = WorkerTool(base: try #require(tools.first { $0.name == "click" }), budget: budget)
            _ = try await verify.call(arguments: GeneratedContent(json: Self.verify))
            #expect(!budget.requiresObservation)
            #expect(budget.freshEvidence().map(\.source) == ["cua verify_state"] && budget.freshEvidence().first?.satisfied == true)
            _ = try await click.call(arguments: GeneratedContent(json: #"{"pid":1,"x":1,"y":1}"#))
            #expect(budget.freshEvidence().isEmpty, "input after a check makes it stale")
        }
    }

    @Test @MainActor func aVerifyStateThatFailedOrCouldNotTellIsNeverCompletionEvidence() async throws {
        for (status, poisons) in [("unsatisfied", true), ("unknown", false)] {
            let budget = WorkerToolBudget(limit: 12)
            try await withFakeDriver(reply: #"{"content":[],"structuredContent":{"status":"\#(status)"}}"#) { host in
                let verify = WorkerTool(base: try #require(try CuaToolCatalog.bundled.tools(named: ["verify_state"], session: "s", host: host).first), budget: budget)
                _ = try await verify.call(arguments: GeneratedContent(json: Self.verify))
                #expect(budget.freshEvidence().isEmpty, "\(status)")
                budget.record(Self.held)
                #expect(budget.freshEvidence().isEmpty == poisons, "\(status): a miss blocks later evidence, an unknown does not")
            }
        }
    }
}
