import Foundation
import os

/// The single path every tool and desktop step reports through. Events reach the
/// chat engine's stream, so they stay ordered with the model's text.
public final class ToolTrace: Sendable {
    private struct State {
        var sink: (@Sendable (ToolStepEvent) -> Void)?
        var subscribers: [UUID: @Sendable (ToolStepEvent) -> Void] = [:]
        var started: [String: ContinuousClock.Instant] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Set around one model call, it learns the first step that call begins, so the call's record can be filed under that step.
    package final class CallScope: Sendable {
        @TaskLocal package static var current: CallScope?
        private let first = OSAllocatedUnfairLock<String?>(initialState: nil)
        var step: String? { first.withLock { $0 } }
        func claim(_ id: String) { first.withLock { $0 = $0 ?? id } }
        private struct Failure { var failed = false, strikes = true, counted = false, stalled = false, refused = false, blocked = false }
        private let outcome = OSAllocatedUnfairLock(initialState: Failure())
        /// Marks that the call gave the model a failure in place of a result. `strikes` false marks one that is not the tool's fault, such as the user's decline, so it never counts toward pausing the tool.
        package func fail(strikes: Bool = true, refused: Bool = false) { outcome.withLock { if !$0.failed { ($0.failed, $0.strikes, $0.refused) = (true, strikes, refused) } } }
        /// Marks that the call returned because a consent was off, so nothing ran. It is not a failure: the model is told what to do instead.
        package func block() { outcome.withLock { $0.blocked = true } }
        var status: ToolCallStatus { outcome.withLock { $0.failed ? ($0.refused ? .refused : .failed) : $0.blocked ? .blocked : .ok } }
        /// Whether a failure ledger should count this call as a failed one. Only the first ledger to ask gets a yes, so a call nested in another is counted once.
        var failed: Bool { outcome.withLock { $0.failed } }
        /// Marks that the call ended by timeout or interruption, so whether it took effect is unknown.
        func stall() { outcome.withLock { $0.stalled = true } }
        var stalled: Bool { outcome.withLock { $0.stalled } }
        func takeStrike() -> Bool { outcome.withLock { guard $0.failed, !$0.counted else { return false }; $0.counted = true; return $0.strikes } }
    }

    public init() {}

    func attach(_ sink: (@Sendable (ToolStepEvent) -> Void)?) { state.withLock { $0.sink = sink } }

    /// Nested agent runs observe the same execution evidence without replacing the parent's stream.
    package func subscribe(_ sink: @escaping @Sendable (ToolStepEvent) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.subscribers[id] = sink }
        return id
    }
    /// The last observer leaving ends the turn, so a step a cancelled or throwing tool never ended is forgotten instead of kept for the process's life.
    package func unsubscribe(_ id: UUID) {
        state.withLock {
            $0.subscribers[id] = nil
            if $0.subscribers.isEmpty { $0.started.removeAll() }
        }
    }
    var openSteps: Int { state.withLock { $0.started.count } }

    @discardableResult
    public func begin(_ name: String, _ argument: String = "") -> String {
        let id = UUID().uuidString
        CallScope.current?.claim(id)
        TurnClock.current?.touch()
        let sink = state.withLock { state in
            state.started[id] = .now
            return Array(state.subscribers.values) + (state.sink.map { [$0] } ?? [])
        }
        for observer in sink { observer(.started(id: id, name: name, argument: Self.brief(argument))) }
        return id
    }

    public func end(_ id: String, _ status: ToolStep.Status = .done, _ result: String = "") {
        TurnClock.current?.touch()
        let (sinks, start) = state.withLock {
            (Array($0.subscribers.values) + ($0.sink.map { [$0] } ?? []), $0.started.removeValue(forKey: id))
        }
        let elapsed = start.map { ContinuousClock.now - $0 } ?? .zero
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        for sink in sinks { sink(.finished(id: id, status: status, result: Self.brief(result), duration: seconds)) }
    }

    /// Reports a sub-agent's start or end, or a card a tool shows, to the stream, ordered with the tool steps.
    public func report(child event: RickEvent) {
        let sinks = state.withLock { Array($0.subscribers.values) + ($0.sink.map { [$0] } ?? []) }
        for sink in sinks { sink(.child(event)) }
    }

    /// Runs `body` as one step. A declined action ends as denied, anything else thrown as failed.
    public func run<T>(_ name: String, _ argument: String = "", summary: (T) -> String = { _ in "" },
                       isolation: isolated (any Actor)? = #isolation,
                       _ body: () async throws -> T) async throws -> T {
        let id = begin(name, argument)
        do {
            let value = try await body()
            end(id, .done, summary(value))
            return value
        } catch {
            if case ChatError.declined = error { end(id, .denied, error.localizedDescription) }
            else if error is CancellationError { end(id, .cancelled, String(localized: "Stopped", bundle: .module, comment: "Result of a tool step the person stopped")) }
            else { end(id, .failed, error.localizedDescription) }
            throw error
        }
    }

    /// First line, bounded: a step row is a label, not a log.
    static func brief(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }
}
