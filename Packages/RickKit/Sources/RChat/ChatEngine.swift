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
    private let suggested = OSAllocatedUnfairLock<[String]>(initialState: [])
    /// The replies the model suggested at the end of its newest answer, read from the line `QuickReplies` takes out of the text.
    public var latestReplies: [String] { suggested.withLock { $0 } }
    /// What the model was sent, one slot per message the turn wrote: a steered message closes a slot and opens the next. A nil slot cannot be replayed.
    private let recording = OSAllocatedUnfairLock<[[Replay.Entry]?]>(initialState: [[]])
    /// The replay of the oldest message not yet taken, which a steer closed, else of the one still open. Nil when it cannot be replayed.
    public func takeReplay() -> Replay? {
        recording.withLock { slots in
            let taken: [Replay.Entry]?
            if slots.count > 1 { taken = slots.removeFirst() } else { taken = slots[0]; slots[0] = [] }
            return taken.flatMap { Replay(entries: $0) }
        }
    }
    public static let contextTrimmedNotice = "Using recent turns to fit the model’s context. Full conversation saved in Chats."
    public init(model: any ChatModel) { self.model = model }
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
                var tags = ReplyTags(), raw = "", shown = ""
                /// Every surface reads the text with its tags taken out; a cue follows the snapshot that holds its sentence. The model's own text stays in the recorded transcript.
                func accept(_ snapshot: String, final: Bool) {
                    raw = snapshot
                    let (unsuggested, replies) = QuickReplies.split(snapshot, final: final)
                    suggested.withLock { $0 = replies }
                    let (text, cues) = tags.accept(snapshot: unsuggested, final: final)
                    if !final || text != shown {
                        shown = text
                        received.withLock { $0.text = text }
                        coalescer.submit(text)
                    }
                    for cue in cues { coalescer.flush { continuation.yield(.cue(cue: cue)) } }
                    if final { coalescer.flush() }
                }
                do {
                    for try await event in model.stream(request) {
                        try Task.checkCancellation()
                        switch event {
                        case .textSnapshot(let snapshot):
                            accept(snapshot, final: false)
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
                        case .toolDetail(let id, let name, let arguments, let result, let status):
                            coalescer.flush { continuation.yield(.toolDetail(id: id, name: name, arguments: arguments, result: result, status: status)) }
                        case .recorded(let entry):
                            recording.withLock { $0[$0.count - 1]?.append(entry) }
                        case .unrecorded:
                            recording.withLock { $0[$0.count - 1] = nil }
                        case .contextTrimmed:
                            recording.withLock { $0[$0.count - 1] = nil }
                            coalescer.flush()
                            continuation.yield(.notice(text: Self.contextTrimmedNotice))
                        case .steered(let text):
                            recording.withLock { $0.append([]) }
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
                        case .outcome(let outcome):
                            coalescer.flush()
                            continuation.yield(outcome.event)
                        case .turnStats(let rounds, let reached, let usage):
                            limit = reached
                            coalescer.flush()
                            continuation.yield(.turnStats(rounds: rounds, limit: reached, usage: usage))
                        case .stop(let reason):
                            completed = true
                            thinking.flush()
                            accept(raw, final: true)
                            if reason == .maxTokens { continuation.yield(.cutOff) }
                            let outcome = limit == nil ? TaskOutcome.completed : .limitReached
                            continuation.yield(.turnEnded(status: outcome.status, outcome: outcome))
                        }
                    }
                    try Task.checkCancellation()
                    if !completed {
                        thinking.flush()
                        accept(raw, final: true)
                        continuation.yield(.failed(message: "The local model stopped before finishing its reply. Try again."))
                    }
                } catch is CancellationError {
                } catch {
                    thinking.flush()
                    accept(raw, final: true)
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

extension TurnOutcome {
    public init(_ kind: OutcomeKind, _ detail: String?) {
        self = switch kind {
        case .done: .done
        case .couldNot: .couldNot(detail ?? "")
        case .needsUser: .needsUser(detail ?? "")
        case .unknown: .unknown
        case .empty: .empty
        case .truncated: .truncated
        }
    }

    var event: RickEvent {
        switch self {
        case .done: .outcome(kind: .done)
        case .couldNot(let reason): .outcome(kind: .couldNot, detail: reason)
        case .needsUser(let question): .outcome(kind: .needsUser, detail: question)
        case .unknown: .outcome(kind: .unknown)
        case .empty: .outcome(kind: .empty)
        case .truncated: .outcome(kind: .truncated)
        }
    }
}
