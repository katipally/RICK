import Foundation
import FoundationModels
import Testing
import os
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
