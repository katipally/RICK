import Foundation
import os

/// Bridges the model's cumulative response snapshots into the chat lifecycle.
/// Snapshots are coalesced so the UI sees about one update per `interval`; the
/// newest one is always delivered before any other event and at the end.
public struct ChatEngine: Sendable {
    private let model: any ChatModel
    private let received = OSAllocatedUnfairLock(initialState: (text: "", thinking: ""))
    private let running = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    /// The newest snapshot the model produced, delivered or not. It stays readable after
    /// the consumer cancels, when undelivered events are gone.
    public var latestText: String { received.withLock { $0.text } }
    public var latestThinking: String { received.withLock { $0.thinking } }
    public static let contextTrimmedNotice = "Using recent turns to fit the model’s context. Full conversation saved in History."
    public init(model: any ChatModel = FoundationChatModel()) { self.model = model }
    /// Cancels the run and waits until the model's work has unwound. Returns false when `timeout` passes first,
    /// so a stuck tool cannot hold the caller forever.
    public func stop(timeout: Duration) async -> Bool {
        guard let task = running.withLock({ $0 }) else { return true }
        task.cancel()
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resume: @Sendable (Bool) -> Void = { value in
                if resumed.withLock({ defer { $0 = true }; return !$0 }) { continuation.resume(returning: value) }
            }
            let timer = Task { do { try await Task.sleep(for: timeout) } catch { return }; resume(false) }
            Task { [model] in
                await task.value
                await model.finished()
                timer.cancel()
                resume(true)
            }
        }
    }

    public func run(_ request: ModelRequest) -> AsyncStream<RickEvent> {
        AsyncStream { continuation in
            let coalescer = SnapshotCoalescer(interval: .milliseconds(50)) { continuation.yield(.textSnapshot(text: $0)) }
            let thinking = SnapshotCoalescer(interval: .milliseconds(50)) { continuation.yield(.thinkingSnapshot(text: $0)) }
            let task = Task {
                received.withLock { $0 = ("", "") }
                continuation.yield(.turnStarted(attempt: 1))
                var completed = false, limit: TurnLimit?
                var names: [String: String] = [:]
                do {
                    for try await event in model.stream(request) {
                        try Task.checkCancellation()
                        switch event {
                        case .textSnapshot(let snapshot):
                            received.withLock { $0.text = snapshot }
                            coalescer.submit(snapshot)
                        case .thinkingSnapshot(let snapshot):
                            received.withLock { $0.thinking = snapshot }
                            thinking.submit(snapshot)
                        case .toolStep(let step):
                            let mapped: RickEvent
                            switch step {
                            case .child(let nested): mapped = nested
                            case .started(let id, let name, let argument):
                                names[id] = name
                                mapped = .toolStarted(name: name, id: id, argument: argument)
                            case .finished(let id, let status, let result, let duration):
                                mapped = .toolFinished(name: names.removeValue(forKey: id) ?? "", id: id, status: status, result: result, ms: Int((duration * 1000).rounded()))
                            }
                            coalescer.flush { continuation.yield(mapped) }
                        case .toolDetail(let id, let name, let arguments, let result):
                            coalescer.flush { continuation.yield(.toolDetail(id: id, name: name, arguments: arguments, result: result)) }
                        case .contextTrimmed:
                            coalescer.flush()
                            continuation.yield(.notice(text: Self.contextTrimmedNotice))
                        case .steered(let text):
                            coalescer.flush()
                            continuation.yield(.steered(text: text))
                        case .notice(let text):
                            coalescer.flush()
                            continuation.yield(.notice(text: text))
                        case .answered(let model, let provider):
                            coalescer.flush()
                            continuation.yield(.answered(model: model, provider: provider))
                        case .retrying(let attempt, let delay, let reason):
                            coalescer.flush()
                            continuation.yield(.retrying(attempt: attempt, delaySeconds: Int(delay.components.seconds), reason: reason))
                        case .turnStats(let rounds, let reached):
                            limit = reached
                            coalescer.flush()
                            continuation.yield(.turnStats(rounds: rounds, limit: reached))
                        case .stop(let reason):
                            completed = true
                            thinking.flush()
                            coalescer.flush()
                            if reason == .maxTokens { continuation.yield(.cutOff) }
                            let outcome = limit == nil ? TaskOutcome.completed : .limitReached
                            continuation.yield(.turnEnded(status: outcome.status, outcome: outcome))
                        }
                    }
                    try Task.checkCancellation()
                    if !completed {
                        thinking.flush()
                        coalescer.flush()
                        continuation.yield(.failed(message: "The local model stopped before finishing its reply. Try again."))
                    }
                } catch is CancellationError {
                } catch {
                    thinking.flush()
                    coalescer.flush()
                    continuation.yield(.failed(message: error.localizedDescription))
                }
                continuation.finish()
            }
            running.withLock { $0 = task }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Delivers the newest value at most once per `interval`. A value that arrives
/// inside the window waits for a trailing delivery, so the last one is never lost.
final class SnapshotCoalescer: Sendable {
    private struct State {
        var pending: String?
        var lastDelivery: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let interval: Duration
    private let deliver: @Sendable (String) -> Void

    init(interval: Duration, deliver: @escaping @Sendable (String) -> Void) {
        self.interval = interval; self.deliver = deliver
    }

    func submit(_ text: String) {
        state.withLock { state in
            let now = ContinuousClock.now
            guard let last = state.lastDelivery, now - last < interval else {
                state.pending = nil
                state.timer?.cancel(); state.timer = nil
                state.lastDelivery = now
                deliver(text)
                return
            }
            state.pending = text
            if state.timer == nil {
                let wait = interval - (now - last)
                state.timer = Task { [self] in
                    try? await Task.sleep(for: wait)
                    flush()
                }
            }
        }
    }

    /// Delivers the pending value, then runs `emit` under the same lock, so nothing can
    /// slip between them.
    func flush(then emit: @Sendable () -> Void = {}) {
        state.withLock { state in
            state.timer?.cancel(); state.timer = nil
            if let text = state.pending {
                state.pending = nil
                state.lastDelivery = .now
                deliver(text)
            }
            emit()
        }
    }
}
