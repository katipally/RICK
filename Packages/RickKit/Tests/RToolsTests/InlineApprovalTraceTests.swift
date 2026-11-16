import Foundation
import Testing
@testable import RChat
import RHome
@testable import RTools

@MainActor
struct InlineApprovalTraceTests {
    /// Runs one approval-gated step and answers it with `answer` once the card is showing.
    private func step(_ answer: (InlineApprovalPresenter, Task<String, Never>) -> Void) async -> (TraceLog, String) {
        let h = Harness()
        defer { h.cleanUp() }
        let presenter = InlineApprovalPresenter(armingDelay: .zero)
        let gate = ToolGate(approver: Approver(settings: h.settings, presenter: presenter, sessionPass: .declined), trace: h.trace)
        let task = Task { @MainActor in
            (try? await gate.run("calendar", "create", "x", ask: { Ask("Add x", .reversibleWrite) }) { "created" }) ?? "cancelled"
        }
        while presenter.current == nil { try? await Task.sleep(for: .milliseconds(5)) }
        answer(presenter, task)
        return (h.log, await task.value)
    }

    @Test func allowingFinishesTheStepAsDone() async {
        let (log, result) = await step { presenter, _ in presenter.decide(.allowOnce) }
        #expect(log.statuses == [.done])
        #expect(result == "created")
    }

    @Test func denyingFinishesTheStepAsDenied() async {
        let (log, result) = await step { presenter, _ in presenter.decide(.deny) }
        #expect(log.statuses == [.denied])
        #expect(result.contains("Declined"))
    }

    @Test func stopDeniesAndTheStepEndsStopped() async {
        let (log, _) = await step { _, task in task.cancel() }
        #expect(log.statuses == [.cancelled])
        #expect(log.results == ["Stopped"])
    }
}
