import Foundation
import os

/// Who holds the controls of a delegated task. A held task stops at the next pause point, between two tool calls, and waits there until the person hands control back.
/// A call already running finishes first. The hold lives in memory: a task that ends or restarts starts free.
public final class TaskControl: Sendable {
    public static let shared = TaskControl()

    /// Seconds without the person's keyboard or mouse after which a hold made by their own hands lifts by itself. Take over never lifts by itself.
    public static let handQuiet: TimeInterval = 20

    /// The id a plain chat turn is held under. Unlike a delegated task it has no record, so it is always holdable: `pause(TaskControl.chat, .hand)` stops the turn at its
    /// next pause point, `hold(for: TaskControl.chat)` and `observe` show that, and `release(TaskControl.chat)` resumes it. Ending the turn (Stop) cancels the wait.
    public static let chat: TaskID = "chat"

    /// The delegated task whose tools are running. A sub-agent inherits its parent's, so one hold covers both.
    @TaskLocal public static var task: TaskID?

    /// `person` pressed Take over. `hand` is the person's own keyboard or mouse, seen while Rick acted.
    public enum Reason: String, Sendable { case person, hand }

    public struct Hold: Sendable, Equatable {
        public var reason: Reason
        public var since: Date
        /// The task has reached a pause point and waits there. False while its current call is still running.
        public var parked: Bool
    }

    /// The window a task last looked at or acted in, which the live view shows.
    public struct Target: Sendable, Equatable {
        public var windowID: Int
        public var pid: Int32
    }

    private struct State {
        var delegated: Set<TaskID> = []
        var holds: [TaskID: Hold] = [:]
        var waiters: [TaskID: [UUID: CheckedContinuation<Void, any Error>]] = [:]
        var targets: [TaskID: Target] = [:]
        var observers: [UUID: @Sendable () -> Void] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// A delegated task started running. Only these and `chat` can be held.
    public func begin(_ id: TaskID) {
        let changed = state.withLock { state -> Bool in
            state.delegated.insert(id)
            state.targets[id] = nil
            return state.holds.removeValue(forKey: id) != nil
        }
        if changed { notify() }
    }

    /// The task's run ended. Anything waiting at a pause point is let go, since the run is being cancelled.
    public func end(_ id: TaskID) {
        let (waiting, changed) = state.withLock { state -> ([CheckedContinuation<Void, any Error>], Bool) in
            state.delegated.remove(id)
            let waiting = state.waiters.removeValue(forKey: id).map { Array($0.values) } ?? []
            return (waiting, state.holds.removeValue(forKey: id) != nil || state.targets.removeValue(forKey: id) != nil)
        }
        waiting.forEach { $0.resume() }
        if changed { notify() }
    }

    /// The id to hold a running turn under: its own for a delegated task, `chat` for any other turn (a recorded chat turn has an id but no delegated task).
    public func holdKey(_ id: TaskID?) -> TaskID {
        id.flatMap { id in state.withLock { $0.delegated.contains(id) } ? id : nil } ?? Self.chat
    }

    public func hold(for id: TaskID?) -> Hold? { id.flatMap { id in state.withLock { $0.holds[id] } } }
    public func target(for id: TaskID) -> Target? { state.withLock { $0.targets[id] } }

    /// Whether a task that is running now can be held: it is delegated and has looked at an app window.
    public func canHold(_ id: TaskID) -> Bool { state.withLock { $0.delegated.contains(id) && $0.targets[id] != nil } }

    /// Holds a delegated task. Does nothing for any other id. Returns whether the task is held now.
    @discardableResult
    public func pause(_ id: TaskID?, _ reason: Reason) -> Bool {
        guard let id else { return false }
        let (added, held) = state.withLock { state -> (Bool, Bool) in
            guard state.delegated.contains(id) || id == Self.chat else { return (false, false) }
            if let existing = state.holds[id] {
                guard existing.reason == .hand, reason == .person else { return (false, true) }
                state.holds[id]?.reason = .person
                return (true, true)
            }
            state.holds[id] = Hold(reason: reason, since: .now, parked: false)
            return (true, true)
        }
        if added { notify() }
        return held
    }

    /// Hands control back. Returns whether the task was held.
    @discardableResult
    public func release(_ id: TaskID) -> Bool {
        let (waiting, was) = state.withLock { state -> ([CheckedContinuation<Void, any Error>], Bool) in
            (state.waiters.removeValue(forKey: id).map { Array($0.values) } ?? [], state.holds.removeValue(forKey: id) != nil)
        }
        waiting.forEach { $0.resume() }
        if was { notify() }
        return was
    }

    /// Remembers the window the task is working in. Cheap enough to call on every computer operation.
    public func note(window: Int?, pid: Int32?, for id: TaskID?) {
        guard let id, let window, window > 0, let pid else { return }
        let changed = state.withLock { state -> Bool in
            guard state.delegated.contains(id) else { return false }
            let target = Target(windowID: window, pid: pid)
            guard state.targets[id] != target else { return false }
            state.targets[id] = target
            return true
        }
        if changed { notify() }
    }

    /// The pause point. Returns at once for a task that is free. For a held one it waits until `release`, then returns true so the caller can tell the model the world may have changed.
    /// The turn's clock stops while it waits, so the person's time does not spend the task's budget. Throws when the task is cancelled. O(1).
    @discardableResult
    public func checkpoint(_ id: TaskID?, clock: TurnClock? = TurnClock.current) async throws -> Bool {
        guard let id, hold(for: id) != nil else { return false }
        clock?.pause()
        defer { clock?.resume() }
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Next { case cancelled, free, parked }
                let next = state.withLock { state -> Next in
                    if Task.isCancelled { return .cancelled }
                    guard state.holds[id] != nil else { return .free }
                    state.waiters[id, default: [:]][token] = continuation
                    state.holds[id]?.parked = true
                    return .parked
                }
                switch next {
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .free: continuation.resume()
                case .parked: notify()
                }
            }
        } onCancel: {
            let waiting = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                let found = state.waiters[id]?.removeValue(forKey: token)
                if state.waiters[id]?.isEmpty == true { state.waiters[id] = nil }
                return found
            }
            waiting?.resume(throwing: CancellationError())
        }
        return true
    }

    /// Tells `handler` whenever a hold or a target changes. It runs on whatever thread made the change and must not block.
    @discardableResult
    public func observe(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = handler }
        return id
    }

    private func notify() {
        let handlers = state.withLock { Array($0.observers.values) }
        handlers.forEach { $0() }
    }
}
