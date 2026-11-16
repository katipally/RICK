import Foundation
import os

/// Whether a side job (suggestions, spotting, dictation cleanup) may use Apple's on-device model now. It has no say over the model chain the user picked for chat:
/// it stays closed while the system is short of memory, and after a failure it stays closed for a doubling wait, so a refused model is not asked again every tick.
public final class OnDeviceGate: Sendable {
    public static let shared = OnDeviceGate(underPressure: { SessionKeeper.shared.isUnderPressure })

    static let firstWait = Duration.seconds(30)
    static let longestWait = Duration.seconds(900)

    private struct State {
        var failures = 0
        var reopens: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let underPressure: @Sendable () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(underPressure: @escaping @Sendable () -> Bool, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.underPressure = underPressure
        self.now = now
    }

    public var isOpen: Bool { !underPressure() && state.withLock { $0.reopens.map { now() >= $0 } ?? true } }

    /// Closes the gate for twice as long as the failure before, unless the failure says nothing about the system: a cancelled call, a refused prompt or one too long for the window.
    public func failed(_ error: Error) {
        switch ErrorClassifier.classify(error) {
        case .cancelled, .guardrail, .contextOverflow: return
        default: break
        }
        state.withLock { state in
            state.failures += 1
            let wait = min(Self.firstWait * (1 << min(state.failures - 1, 6)), Self.longestWait)
            state.reopens = now().advanced(by: wait)
        }
    }

    public func succeeded() { state.withLock { $0.failures = 0 } }
}
