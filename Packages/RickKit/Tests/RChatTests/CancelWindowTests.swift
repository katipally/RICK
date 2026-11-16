import Foundation
import RHome
import Testing
@testable import RChat
import RTestSupport

@MainActor private final class Allowing: ApprovalPresenter {
    private(set) var asked = 0
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked += 1; return .allowOnce }
}

@MainActor private func makeApprover(window: CancelWindow?, enabled: Bool = true) throws -> (Approver, Allowing) {
    let url = TestScratch.url("rick-cancel-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try file.update { $0.approvalMode = .askOnce; $0.alwaysAllow = [send().key]; $0.cancelWindow = enabled }
    let presenter = Allowing()
    let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
    approver.cancelWindow = window
    return (approver, presenter)
}

private func send(caller: String = "chat", risk: Risk = .externalEffect, task: TaskID? = nil) -> ApprovalRequest {
    ApprovalRequest(tool: "mail", action: "send", summary: "Send the note to Ana", risk: risk, taskID: task, caller: caller)
}

@MainActor private func counting(_ window: CancelWindow) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while window.current == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor
struct CancelWindowTests {
    @Test func aSendTheUserAlwaysAllowedWaitsOutTheWindowThenRuns() async throws {
        let window = CancelWindow(window: .milliseconds(500))
        let (approver, presenter) = try makeApprover(window: window)
        let start = ContinuousClock.now
        async let done: Authorization = approver.authorize(send())
        await counting(window)
        #expect(window.current?.headline == "Send the note to Ana")
        _ = try await done
        #expect(ContinuousClock.now - start >= .milliseconds(450))
        #expect(window.current == nil && presenter.asked == 0)
    }

    @Test func cancellingDoesNotRunItAndTellsTheModelNotToRetry() async throws {
        let window = CancelWindow(window: .seconds(30))
        let (approver, _) = try makeApprover(window: window)
        let task = Task { try await approver.authorize(send()) }
        await counting(window)
        window.cancel()
        let error = await #expect(throws: ChatError.self) { try await task.value }
        guard case .declined(let message)? = error else { Issue.record("not a decline"); return }
        #expect(message.contains("Cancelled by the user") && message.contains("Do not retry"))
        #expect(window.current == nil)
    }

    @Test func stoppingTheRunEndsTheCountdownAsACancellation() async throws {
        let window = CancelWindow(window: .seconds(30))
        let (approver, _) = try makeApprover(window: window)
        let task = Task { try await approver.authorize(send()) }
        await counting(window)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(window.current == nil)
    }

    @Test func noOneToCancelMeansNoWait() async throws {
        let window = CancelWindow(window: .seconds(30))
        let (approver, _) = try makeApprover(window: window)
        try await approver.authorize(send(caller: "task"))
        try await approver.authorize(send(caller: "cli"))
        let routine = TaskID("t_routine")
        approver.setUnattended(routine, true)
        await #expect(throws: ChatError.self) { try await approver.authorize(send(task: routine)) }
        try await approver.authorize(send(risk: .reversibleWrite))
        let (off, _) = try makeApprover(window: window, enabled: false)
        try await off.authorize(send())
        let (headless, _) = try makeApprover(window: nil)
        try await headless.authorize(send())
        #expect(window.current == nil)
    }

    @Test func parallelCountdownsTakeTurns() async throws {
        let window = CancelWindow(window: .milliseconds(60))
        let (approver, _) = try makeApprover(window: window)
        let start = ContinuousClock.now
        async let a: Authorization = approver.authorize(send())
        async let b: Authorization = approver.authorize(send())
        _ = try await (a, b)
        #expect(ContinuousClock.now - start >= .milliseconds(110))
    }

    @Test func remainingRoundsUpAndNeverGoesNegative() {
        let now = Date.now
        let pending = CancelWindow.Pending(id: UUID(), headline: "x", endsAt: now.addingTimeInterval(4.2))
        #expect(pending.remaining(at: now) == 5 && pending.remaining(at: now.addingTimeInterval(4)) == 1)
        #expect(pending.remaining(at: now.addingTimeInterval(60)) == 0)
    }
}
