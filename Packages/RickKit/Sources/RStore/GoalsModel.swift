import Foundation
import Observation

/// What the Goals screens show, on the Mac and on the phone: the open and finished goals, kept current as they change here or arrive from iCloud. A change goes through the store, which announces it, so the list reads again by itself.
@MainActor @Observable
public final class GoalsModel {
    public private(set) var goals: [Goal] = []
    public private(set) var loaded = false
    /// Why the last change did not go through, in words the person can read. Cleared by the next one.
    public private(set) var failure: String?
    /// The goals a routine works on, one step each time.
    public private(set) var working: Set<String> = []
    @ObservationIgnored private var store: GoalStore?

    public init() {}

    public func attach(_ store: GoalStore) { self.store = store }

    public var open: [Goal] { goals.filter { $0.status == .active || $0.status == .paused } }
    public var finished: [Goal] { goals.filter { $0.status == .done } }
    public var activeCount: Int { goals.lazy.filter { $0.status == .active }.count }

    public func refresh() async {
        guard let store else { return }
        do { goals = try await store.list([.active, .paused, .done]); working = try await store.workingGoals() } catch { failure = error.localizedDescription }
        loaded = true
    }

    /// Reads now, then again after each change, until its task is cancelled.
    public func follow() async {
        await refresh()
        for await _ in NotificationCenter.default.notifications(named: .rickGoalsChanged) { await refresh() }
    }

    public func setStatus(_ goal: Goal, _ status: GoalStatus) async { await perform { _ = try await $0.setStatus(goal.id, status) } }
    public func toggle(_ goal: Goal, step index: Int) async { await perform { _ = try await $0.toggleMilestone(goal.id, at: index) } }
    public func resolve(_ goal: Goal, accepting: Bool) async { await perform { _ = try await $0.resolve(goal.id, accepting: accepting) } }
    public func remove(_ goal: Goal) async { await perform { try await $0.remove(goal.id) } }

    /// Starts a daily routine that works on the goal, or stops it. The Mac may also set it up by telling Rick, with other days or hours.
    public func work(_ goal: Goal, on: Bool) async {
        await perform { store in
            if on { _ = try await store.startWork(goal.id, schedule: try .daily(at: String(format: "%02d:00", GoalStore.workHour), days: nil)) } else { try await store.stopWork(goal.id) }
        }
        await refresh()
    }

    private func perform(_ change: (GoalStore) async throws -> Void) async {
        guard let store else { return }
        failure = nil
        do { try await change(store) } catch { failure = error.localizedDescription }
    }
}
