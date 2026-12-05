import Foundation
import RCore
import RHome
import os

/// Working time of one turn. Waiting on a person is paused, so a slow answer to an approval neither spends the
/// wall-clock budget nor looks like a stall. Monotonic, so a sleeping Mac does not count either.
public final class TurnClock: Sendable {
    @TaskLocal public static var current: TurnClock?

    private struct State {
        var started: ContinuousClock.Instant
        var touched: ContinuousClock.Instant
        var waiting = 0
        var waitingSince: ContinuousClock.Instant
        var waited = Duration.zero
        var steerer: ObjectIdentifier?
        var usage = TurnUsage()
        var toolCalls: Int
        /// Input plus output tokens of the turn's rounds and of every turn run inside it, as the loop counted them.
        var spent = 0
        var allowance: TokenAllowance?
    }
    private let state: OSAllocatedUnfairLock<State>
    private let now: @Sendable () -> ContinuousClock.Instant
    private let parent: TurnClock?
    /// The turn's tool-call limit, so a tool gate inside the turn counts against the same number the loop does.
    public var toolCalls: Int { state.withLock { $0.toolCalls } }

    /// A clock made inside another turn's work (a sub-agent) reports its waits and progress to that turn too.
    public init(toolCalls: Int = TurnBudget.standard.toolCalls, parent: TurnClock? = TurnClock.current, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.parent = parent; self.now = now
        let start = now()
        state = OSAllocatedUnfairLock(initialState: State(started: start, touched: start, waitingSince: start, toolCalls: toolCalls))
    }

    /// Raises the limit when the turn takes its long budget. It never lowers one.
    func allow(toolCalls: Int) { state.withLock { $0.toolCalls = max($0.toolCalls, toolCalls) } }

    /// Adds what a model request used to the turn, and to the turn this one is a sub-agent of.
    public func record(_ used: TurnUsage) {
        state.withLock { $0.usage += used }
        parent?.record(used)
    }

    /// A billed request made outside the loop's rounds, such as a provider's web search: its usage is recorded and its tokens count against the turn's and the day's limits, once.
    public func bill(_ used: TurnUsage) {
        record(used)
        spend(used.total)
    }

    /// Everything the turn's model requests used so far.
    public var usage: TurnUsage { state.withLock { $0.usage } }

    /// Sets what the turn may spend in tokens. Only a turn that runs inside no other adds to the day, so a sub-agent's tokens count once.
    func meter(_ allowance: TokenAllowance?) { state.withLock { $0.allowance = allowance } }

    /// Whether this turn or one it runs inside is billed per token, so a round the provider did not count is estimated.
    var metered: Bool { state.withLock { $0.allowance != nil } || parent?.metered == true }

    /// Adds a round's tokens to this turn, the turns it runs inside, and the day of the outermost. O(depth).
    func spend(_ tokens: Int) {
        let day = state.withLock { state in state.spent += tokens; return parent == nil ? state.allowance?.ledger : nil }
        day?.add(tokens)
        parent?.spend(tokens)
    }

    /// The token limit this turn, or one it runs inside, has reached, or nil. O(depth).
    var tokenLimit: TurnLimit? {
        let (spent, allowance) = state.withLock { ($0.spent, $0.allowance) }
        if let allowance {
            if spent >= allowance.turn { return .tokens }
            if allowance.ledger.isSpent(limit: allowance.day) { return .dailyTokens }
            if let monthly = allowance.monthly, !monthly.ledger.allows(.chat, cap: monthly.cap) { return .monthlySpend }
        }
        return parent?.tokenLimit
    }

    public func touch() {
        state.withLock { $0.touched = now() }
        parent?.touch()
    }

    public func pause() {
        state.withLock { state in
            if state.waiting == 0 { state.waitingSince = now() }
            state.waiting += 1
        }
        parent?.pause()
    }

    public func resume() {
        state.withLock { state in
            guard state.waiting > 0 else { return }
            state.waiting -= 1
            guard state.waiting == 0 else { return }
            state.waited += now() - state.waitingSince
            state.touched = now()
        }
        parent?.resume()
    }

    /// True while someone is waiting on a person, such as an approval.
    public var isWaiting: Bool { state.withLock { $0.waiting > 0 } }

    /// Set while a new message is cutting the current step short, so a loop inside it can tell that from Stop.
    public var steered: Bool { state.withLock { $0.steerer != nil } || parent?.steered == true }
    func markSteered(by owner: ObjectIdentifier) { state.withLock { $0.steerer = owner } }
    /// Only the step that set the flag clears it, so a late cleanup cannot erase a later step's.
    func clearSteered(by owner: ObjectIdentifier) { state.withLock { if $0.steerer == owner { $0.steerer = nil } } }

    /// Time spent working since the clock started, not counting waits.
    public var elapsed: Duration {
        state.withLock { state in
            let current = now()
            let waiting = state.waiting > 0 ? current - state.waitingSince : .zero
            return current - state.started - state.waited - waiting
        }
    }

    /// Time since the last sign of progress. Zero while someone is waiting on a person.
    public var idle: Duration { state.withLock { $0.waiting > 0 ? .zero : now() - $0.touched } }
}

/// The model gave no token for `limit`.
struct ModelStall: Error, LocalizedError {
    var limit: Duration
    var errorDescription: String? { "The model stopped responding for \(limit.components.seconds) seconds." }
}

/// A new message cut the current step short. Finished work stays, and the turn goes on.
struct StepInterrupt: Error {}

/// The tool did not report progress for `limit`.
struct ToolStall: Error {
    var limit: Duration
}

/// The turn's working time ran out while a tool was still running.
struct WallClockSpent: Error {}

/// Runs `work` under `clock` and gives up with `onStall` once the clock has seen no progress for `limit`, or with `WallClockSpent` once the clock's working time reaches `deadline`.
/// The caller is released even when `work` ignores cancellation. O(1) per check, one check per `limit / 10`, at most once a second.
/// With `steer`, a message that waits for `steerGrace` of working time (not counting a wait on a person) ends `work` with `StepInterrupt`.
/// The child is then given up to 2 seconds to unwind, so two model requests never overlap.
func stallGuarded<T: Sendable>(_ clock: TurnClock, limit: Duration, onStall: Error, steer: SteerQueue? = nil, steerGrace: Duration = .zero, deadline: Duration? = nil, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let race = StallRace<T>()
    let owner = ObjectIdentifier(race)
    clock.touch()
    let task = Task { race.resolve(await Result { try await TurnClock.$current.withValue(clock, operation: { try await work() }) }) }
    let tick = min(max(limit / 10, .milliseconds(5)), .seconds(1))
    let watchdog = Task {
        while !Task.isCancelled {
            try? await Task.sleep(for: tick)
            let spent = deadline.map { clock.elapsed >= $0 } ?? false
            guard spent || clock.idle >= limit else { continue }
            race.resolve(.failure(spent ? WallClockSpent() : onStall))
            task.cancel()
            return
        }
    }
    let watcher = steer.map { steer in
        Task {
            let step = min(max(steerGrace / 10, .milliseconds(50)), .seconds(1))
            var calm = Duration.zero
            while !Task.isCancelled {
                await steer.arrival()
                calm = .zero
                while !Task.isCancelled, !steer.pending.isEmpty {
                    if !clock.isWaiting, calm >= steerGrace {
                        if race.resolve(.failure(StepInterrupt()), onWin: { clock.markSteered(by: owner) }) { task.cancel() }
                        return
                    }
                    try? await Task.sleep(for: step)
                    if !clock.isWaiting { calm += step }
                }
            }
        }
    }
    defer { watchdog.cancel(); watcher?.cancel() }
    let result = await withTaskCancellationHandler { await race.value() } onCancel: {
        task.cancel()
        race.resolve(.failure(CancellationError()))
    }
    if case .failure(let error) = result, error is StepInterrupt {
        let unwound = StallRace<Void>()
        // The race stays alive until the cleanup ran, so a later step cannot be handed its address as its owner.
        Task { _ = await task.value; withExtendedLifetime(race) { clock.clearSteered(by: owner) }; unwound.resolve(.success(())) }
        Task { try? await Task.sleep(for: .seconds(2)); unwound.resolve(.success(())) }
        _ = await withTaskCancellationHandler { await unwound.value() } onCancel: { unwound.resolve(.success(())) }
    }
    return try result.get()
}

extension Result where Failure == Error {
    fileprivate init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

private final class StallRace<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, Error>?
        var continuation: CheckedContinuation<Result<T, Error>, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// True when this call decided the race.
    @discardableResult
    func resolve(_ result: Result<T, Error>, onWin: @Sendable () -> Void = {}) -> Bool {
        let (won, waiting) = state.withLock { state -> (Bool, CheckedContinuation<Result<T, Error>, Never>?) in
            guard state.result == nil else { return (false, nil) }
            onWin()
            state.result = result
            defer { state.continuation = nil }
            return (true, state.continuation)
        }
        waiting?.resume(returning: result)
        return won
    }

    func value() async -> Result<T, Error> {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Result<T, Error>? in
                if let result = state.result { return result }
                state.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
