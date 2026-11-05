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

    public init() {}

    func attach(_ sink: (@Sendable (ToolStepEvent) -> Void)?) { state.withLock { $0.sink = sink } }

    /// Nested agent runs observe the same execution evidence without replacing the parent's stream.
    package func subscribe(_ sink: @escaping @Sendable (ToolStepEvent) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.subscribers[id] = sink }
        return id
    }
    package func unsubscribe(_ id: UUID) { state.withLock { $0.subscribers[id] = nil } }

    @discardableResult
    public func begin(_ name: String, _ argument: String = "") -> String {
        let id = UUID().uuidString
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
            else { end(id, .failed, error is CancellationError ? String(localized: "Stopped", bundle: .module, comment: "Result of a tool step the person stopped") : error.localizedDescription) }
            throw error
        }
    }

    /// First line, bounded: a step row is a label, not a log.
    static func brief(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }
}
