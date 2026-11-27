import Foundation
import FoundationModels
import RHome
import os

/// Whether a side job (suggestions, spotting) may use Apple's on-device model now, when that is the model the person selected. It has no say over which model that is:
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

/// Why a background job may not run now. A job that gets one returns quietly: it moves no mark and counts no failure.
public enum SideJobRefusal: Error, Equatable, Sendable { case noModel, budgetSpent, offline }

/// Where a side job (spotting, memory suggestions, meeting summaries) runs: the model the person selected, and nowhere while none is selected.
/// The app points `use` at it once. A job that gets nil does not run, and nothing else answers in its place.
/// Background learning on a billed model also has a budget: its own day count, capped at the unattended limit, which counts toward the shared day as well.
public enum SideModel {
    private static let source = OSAllocatedUnfairLock<@Sendable () async -> LocalBackend?>(initialState: { nil })
    private static let allowanceSource = OSAllocatedUnfairLock<@Sendable () async -> SideAllowance?>(initialState: { nil })

    /// `allowance` nil (the default) meters nothing, so tests and the CLI keep working.
    public static func use(_ backend: @escaping @Sendable () async -> LocalBackend?, allowance: @escaping @Sendable () async -> SideAllowance? = { nil }) {
        source.withLock { $0 = backend }
        allowanceSource.withLock { $0 = allowance }
    }

    /// The backend a side job may use now, or nil. Apple's on-device model also needs a free session and an open gate; a model elsewhere is asked every time.
    public static func backend() async -> LocalBackend? {
        guard let backend = await source.withLock({ $0 })() else { return nil }
        return backend.provider != nil || AppleSystemModel.status.isAvailable && !FoundationChatModel.isRunning && OnDeviceGate.shared.isOpen ? backend : nil
    }

    /// The selected model for a background job, or why it may not run now. Only a billed backend (`metered`) is held to the budget and the network.
    public static func admit() async throws(SideJobRefusal) -> LocalBackend {
        guard let backend = await Self.backend() else { throw .noModel }
        try await admits(backend)
        return backend
    }

    /// The same checks for a backend the caller already has (the skill review's `kit.remote`).
    public static func admits(_ backend: LocalBackend) async throws(SideJobRefusal) {
        guard backend.metered, let allowance = await allowanceSource.withLock({ $0 })() else { return }
        guard allowance.online else { throw .offline }
        guard !allowance.background.isSpent(limit: allowance.backgroundLimit), !allowance.day.isSpent(limit: allowance.dayLimit) else { throw .budgetSpent }
    }

    /// Adds what `session` used to the background count and the day, when `metered`. A session that reports nothing is estimated from `characters` (sent plus received text).
    public static func spent(_ session: LanguageModelSession, metered: Bool, characters: Int) async {
        guard metered, let allowance = await allowanceSource.withLock({ $0 })() else { return }
        let reported = session.usage.input.totalTokenCount + session.usage.output.totalTokenCount
        let used = reported > 0 ? reported : Int(RickLimits.Tokens.tokens(characters: Double(max(characters, 0))))
        allowance.background.add(used)
        allowance.day.add(used)
    }

    /// Only Apple's on-device model has a gate to close.
    public static func failed(_ error: Error, on backend: LocalBackend) { if backend.provider == nil { OnDeviceGate.shared.failed(error) } }
}
