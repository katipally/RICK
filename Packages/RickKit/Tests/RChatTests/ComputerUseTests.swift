import Foundation
import FoundationModels
import Testing
@testable import RChat

private actor ToolProbe {
    var calls = 0
    func record() { calls += 1 }
}

@Generable private struct ProbeArguments { var request: String }
private struct LocalProbeTool: Tool {
    let name = "lookup_test_code"
    let description = "Look up the current test code. The code is available only from this tool."
    let probe: ToolProbe
    func call(arguments: ProbeArguments) async throws -> String {
        await probe.record()
        return "The current test code is RICK-LOCAL-7429."
    }
}

/// Exercises the same adapter/tool injection as chat, without controlling any app.
func checkAppleLocalToolCalling() async throws {
    let probe = ToolProbe()
    let model = AppleFoundationModel(tools: [LocalProbeTool(probe: probe)])
    var text = ""
    for try await event in model.stream(ModelRequest(
        system: "Use lookup_test_code to retrieve the code requested by the user. Report the returned code exactly.",
        messages: [.user("Look up the current test code using lookup_test_code and tell me the result.")], maxTokens: 512)) {
        if case .textSnapshot(let snapshot) = event { text = snapshot }
    }
    #expect(await probe.calls > 0)
    #expect(text.contains("RICK-LOCAL-7429"))
}

@Test @MainActor func computerUseOffRejectsBeforeApproval() async {
    var approvals = 0
    let session = ComputerUseSession(isEnabled: { false }, approve: { _ in approvals += 1; return true })
    do {
        _ = try await session.execute(.init(operation: "press", bundleID: "example", elementID: "invented", text: ""))
        Issue.record("Disabled computer use must reject execution")
    } catch { #expect(error.localizedDescription.contains("off")) }
    #expect(approvals == 0)
}

@Test @MainActor func computerUseBudgetCannotBeBypassedWithInvalidCalls() async throws {
    let session = ComputerUseSession(isEnabled: { true }, approve: { _ in
        Issue.record("Invalid operations must never request approval"); return false
    })
    let args = ComputerArguments(operation: "shell", bundleID: "", elementID: "", text: "")
    for _ in 0..<12 {
        let output = try await session.execute(args)
        #expect(output.contains("Unsupported"))
    }
    do {
        _ = try await session.execute(args)
        Issue.record("Expected call limit")
    } catch { #expect(error.localizedDescription.contains("12-call")) }
}

@Test @MainActor func cancelledComputerUseDoesNotExecute() async {
    let session = ComputerUseSession(isEnabled: { true }, approve: { _ in
        Issue.record("Cancelled calls cannot request approval"); return true
    })
    let task = Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        return try await session.execute(.init(operation: "apps", bundleID: "", elementID: "", text: ""))
    }
    do {
        _ = try await task.value
        Issue.record("Expected cancellation")
    } catch { #expect(error is CancellationError) }
}
