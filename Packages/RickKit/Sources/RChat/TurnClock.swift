import Foundation
import os

/// Working time of one turn. Waiting on a person is paused, so a slow answer to an approval neither spends the
/// wall-clock budget nor looks like a stall. Monotonic, so a sleeping Mac does not count either.
public final class TurnClock: Sendable {
    @TaskLocal public static var current: TurnClock?

    private struct State {
        var started = ContinuousClock.now
        var touched = ContinuousClock.now
        var waiting = 0
        var waitingSince = ContinuousClock.now
        var waited = Duration.zero
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let parent: TurnClock?
    /// The turn's tool-call limit, so a tool gate inside the turn counts against the same number the loop does.
    public let toolCalls: Int

    /// A clock made inside another turn's work (a sub-agent) reports its waits and progress to that turn too.
    public init(toolCalls: Int = TurnBudget.standard.toolCalls, parent: TurnClock? = TurnClock.current) { self.toolCalls = toolCalls; self.parent = parent }

    public func touch() {
        state.withLock { $0.touched = .now }
        parent?.touch()
    }

    public func pause() {
        state.withLock { state in
            if state.waiting == 0 { state.waitingSince = .now }
            state.waiting += 1
        }
        parent?.pause()
    }

    public func resume() {
        state.withLock { state in
            guard state.waiting > 0 else { return }
            state.waiting -= 1
            guard state.waiting == 0 else { return }
            state.waited += .now - state.waitingSince
            state.touched = .now
        }
        parent?.resume()
    }

    /// Time spent working since the clock started, not counting waits.
    public var elapsed: Duration {
        state.withLock { state in
            let waiting = state.waiting > 0 ? .now - state.waitingSince : .zero
            return .now - state.started - state.waited - waiting
        }
    }

    /// Time since the last sign of progress. Zero while someone is waiting on a person.
    public var idle: Duration { state.withLock { $0.waiting > 0 ? .zero : .now - $0.touched } }
}

/// The model gave no token for `limit`.
struct ModelStall: Error, LocalizedError {
    var limit: Duration
    var errorDescription: String? { "The model stopped responding for \(limit.components.seconds) seconds." }
}

/// The tool did not report progress for `limit`.
struct ToolStall: Error {
    var limit: Duration
}

/// Runs `work` under `clock` and gives up with `onStall` once the clock has seen no progress for `limit`.
/// The caller is released even when `work` ignores cancellation. O(1) per check, one check per `limit / 10`, at most once a second.
func stallGuarded<T: Sendable>(_ clock: TurnClock, limit: Duration, onStall: Error, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let race = StallRace<T>()
    clock.touch()
    let task = Task { race.resolve(await Result { try await TurnClock.$current.withValue(clock, operation: work) }) }
    let tick = min(max(limit / 10, .milliseconds(5)), .seconds(1))
    let watchdog = Task {
        while !Task.isCancelled {
            try? await Task.sleep(for: tick)
            guard clock.idle >= limit else { continue }
            race.resolve(.failure(onStall))
            task.cancel()
            return
        }
    }
    defer { watchdog.cancel() }
    return try await withTaskCancellationHandler { try await race.value().get() } onCancel: {
        task.cancel()
        race.resolve(.failure(CancellationError()))
    }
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

    func resolve(_ result: Result<T, Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<Result<T, Error>, Never>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(returning: result)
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
