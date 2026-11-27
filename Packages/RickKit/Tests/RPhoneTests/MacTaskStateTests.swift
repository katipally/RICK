import Foundation
import RCore
import Testing
@testable import RPhone

struct MacTaskStateTests {
    @Test func engineStatusesMapToTheRelayStates() {
        let expected: [TaskStatus: MacTaskState] = [
            .queued: .claimed, .running: .running, .waiting: .waiting, .paused: .waiting, .needsApproval: .needsApproval,
            .needsInput: .needsInput, .completed: .done, .failed: .failed, .cancelled: .cancelled
        ]
        for status in TaskStatus.allCases { #expect(MacTaskState(engine: status, outcome: nil) == expected[status], "\(status)") }
        #expect(MacTaskState(engine: .failed, outcome: .modelUnavailable) == .failed)
    }

    @Test func onlyTheThreeEndStatesAreTerminal() {
        #expect(Set(MacTaskState.allCases.filter(\.isTerminal)) == [.done, .failed, .cancelled])
    }

    @Test func limitsAreConsistent() {
        #expect(WorkLimits.stepCoalesce > .zero)
        #expect(WorkLimits.leaseRenew < WorkLimits.leaseTTL)
        #expect(WorkLimits.stepsPerBatch > 0 && WorkLimits.stepsPerBatch <= WorkLimits.maxStepsPerTask)
        #expect([WorkLimits.titleMax, WorkLimits.detailMax, WorkLimits.progressMax, WorkLimits.summaryMax, WorkLimits.reportMax].allSatisfy { $0 > 0 })
        #expect(WorkLimits.queueExpiry > 0 && WorkLimits.holdToAllowMs > 0 && WorkLimits.macSafetyTolerance < WorkLimits.macSafetyInterval)
        #expect(WorkLimits.staleWhileHolding < WorkLimits.staleOtherwise)
        #expect(!WorkLimits.phonePoll.isEmpty && WorkLimits.phonePoll == WorkLimits.phonePoll.sorted() && !WorkLimits.macActivePoll.isEmpty)
    }
}
