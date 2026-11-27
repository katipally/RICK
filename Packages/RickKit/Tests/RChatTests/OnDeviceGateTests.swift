import Foundation
import FoundationModels
import Testing
import os
import RHome
@testable import RChat

@Suite struct OnDeviceGateTests {
    private final class Clock: Sendable {
        private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
        private let start = ContinuousClock.now
        var now: ContinuousClock.Instant { start.advanced(by: offset.withLock { $0 }) }
        func advance(_ by: Duration) { offset.withLock { $0 += by } }
    }

    private struct Refused: Error {}

    private func gate(_ clock: Clock, pressure: OSAllocatedUnfairLock<Bool> = .init(initialState: false)) -> OnDeviceGate {
        OnDeviceGate(underPressure: { pressure.withLock { $0 } }, now: { clock.now })
    }

    @Test func aFailureClosesTheGateForADoublingWait() {
        let clock = Clock()
        let gate = gate(clock)
        #expect(gate.isOpen)
        gate.failed(Refused())
        #expect(!gate.isOpen)
        clock.advance(.seconds(31))
        #expect(gate.isOpen)
        gate.failed(Refused())
        clock.advance(.seconds(31))
        #expect(!gate.isOpen)
        clock.advance(.seconds(30))
        #expect(gate.isOpen)
    }

    @Test func theWaitStopsDoublingAtItsCap() {
        let clock = Clock()
        let gate = gate(clock)
        for _ in 0..<20 { gate.failed(Refused()) }
        clock.advance(OnDeviceGate.longestWait + .seconds(1))
        #expect(gate.isOpen)
    }

    @Test func aSuccessRestartsTheWait() {
        let clock = Clock()
        let gate = gate(clock)
        gate.failed(Refused())
        gate.failed(Refused())
        gate.succeeded()
        gate.failed(Refused())
        clock.advance(.seconds(31))
        #expect(gate.isOpen)
    }

    @Test func aCancelledCallOrARefusedPromptSaysNothingAboutTheSystem() {
        let gate = gate(Clock())
        gate.failed(CancellationError())
        gate.failed(LanguageModelError.guardrailViolation(.init(debugDescription: "no")))
        #expect(gate.isOpen)
    }

    @Test func memoryPressureHoldsTheGateShutWithoutAnyFailure() {
        let pressure = OSAllocatedUnfairLock(initialState: true)
        let gate = gate(Clock(), pressure: pressure)
        #expect(!gate.isOpen)
        pressure.withLock { $0 = false }
        #expect(gate.isOpen)
    }
}

/// Sets the global `SideModel` sources and puts them back, so it runs alone.
@Suite(.serialized) struct SideModelBudgetTests {
    private func backend(metered: Bool) -> LocalBackend {
        var backend = LocalBackend(model: SystemLanguageModel.default, contextSize: 4_096) { _, _ in 0 }
        (backend.provider, backend.metered) = ("test", metered)
        return backend
    }

    private func allowance(online: Bool = true, spent: Int = 0, daySpent: Int = 0) -> SideAllowance {
        let background = TokenLedger(url: nil), day = TokenLedger(url: nil)
        background.add(spent)
        day.add(daySpent)
        return SideAllowance(background: background, backgroundLimit: 1_000, day: day, dayLimit: 10_000, online: online)
    }

    private func using(_ backend: LocalBackend?, _ allowance: SideAllowance?, _ body: () async throws -> Void) async rethrows {
        SideModel.use({ backend }, allowance: { allowance })
        defer { SideModel.use({ nil }) }
        try await body()
    }

    @Test func aBilledModelIsRefusedWithoutAModelOfflineOrOverBudget() async throws {
        await using(nil, allowance()) { await #expect(throws: SideJobRefusal.noModel) { try await SideModel.admit() } }
        await using(backend(metered: true), allowance(online: false)) { await #expect(throws: SideJobRefusal.offline) { try await SideModel.admit() } }
        await using(backend(metered: true), allowance(spent: 1_000)) { await #expect(throws: SideJobRefusal.budgetSpent) { try await SideModel.admit() } }
        await using(backend(metered: true), allowance(daySpent: 10_000)) { await #expect(throws: SideJobRefusal.budgetSpent) { try await SideModel.admit() } }
        try await using(backend(metered: true), allowance()) { let admitted = try await SideModel.admit(); #expect(admitted.provider == "test") }
        try await using(backend(metered: false), allowance(online: false, spent: 5_000)) { let admitted = try await SideModel.admit(); #expect(admitted.provider == "test") }
        try await using(backend(metered: true), nil) { try await SideModel.admits(backend(metered: true)) }
    }

    @Test func spendingCountsOnlyABilledModelAndEstimatesWhatWentUnreported() async {
        let budget = allowance()
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: "")
        await using(backend(metered: true), budget) {
            await SideModel.spent(session, metered: false, characters: 700)
            #expect(budget.background.today().used == 0 && budget.day.today().used == 0)
            await SideModel.spent(session, metered: true, characters: 700)
        }
        let estimated = Int(RickLimits.Tokens.tokens(characters: 700))
        #expect(estimated > 0 && budget.background.today().used == estimated && budget.day.today().used == estimated)
    }
}
