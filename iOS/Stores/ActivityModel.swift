import Foundation
import RHome
import RPhone
import RStore

/// Everything that runs or waits for the person, in the groups the Activity page shows: Mac tasks and approvals from the work snapshot, watches, reminders, timers and follow-ups from the agenda.
@MainActor @Observable
final class ActivityModel {
    struct Item: Identifiable, Equatable {
        let id: String
        var title: String
        var detail: String
        var onMac: Bool
        var task: MacTaskView?
        var approval: ApprovalView?
        var reminder: AgendaItem?
    }

    struct Groups: Equatable {
        var needsYou: [Item] = []
        var inFlight: [Item] = []
        var watching: [AgendaItem] = []
        var waiting: [Item] = []
        var scheduled: [AgendaItem] = []
        var recentlyDone: [Item] = []
    }

    private(set) var groups = Groups()
    /// Why the last change did not go through, in words the person can read. Cleared by the next one.
    private(set) var failure: String?
    /// The soonest time a scheduled item comes due, which moves it to Needs you with no event to say so.
    var nextDueAt: Date? { groups.scheduled.lazy.filter(\.isLive).compactMap(\.nextAt).min() }

    @ObservationIgnored private var store: AgendaStore?
    @ObservationIgnored private var work = MacWorkSnapshot()
    @ObservationIgnored private var agenda: [AgendaItem] = []
    @ObservationIgnored private var coalescing: Task<Void, Never>?

    private static let doneLimit = 20, detailLimit = 160
    private static let coalesce = Duration.milliseconds(500)

    func attach(_ store: AgendaStore) { self.store = store }

    /// Rebuilds from a new work snapshot. O(T + A + G) for the tasks and approvals in it (at most 60 tasks) and the agenda items held.
    func apply(_ snapshot: MacWorkSnapshot) {
        work = snapshot
        rebuild()
    }

    /// Reads every item that has not ended, at most `AgendaStore.maxActive`. O(n log n) in the store.
    func refresh() async {
        guard let store else { return }
        do { agenda = try await store.list(Set(AgendaKind.allCases)) } catch { RickLog.error("Activity could not read the agenda: \(error.localizedDescription)") }
        rebuild()
    }

    /// An item changed here or came from iCloud. One refresh for a burst.
    func scheduleChanged() {
        coalescing?.cancel()
        coalescing = Task { [self] in
            guard (try? await Task.sleep(for: Self.coalesce)) != nil else { return }
            await refresh()
        }
    }

    /// Pauses or resumes a watch everywhere; the Mac, which runs it, follows when the change syncs.
    func setPaused(_ id: String, _ paused: Bool) async { await change { _ = try await $0.setStatus(id, paused ? .paused : .open, now: .now) } }
    /// Marks a reminder done: one that fires once ends, a repeating one moves to its next time.
    func complete(_ id: String) async { await change { _ = try await $0.complete(id, at: .now) } }
    /// Removes the item on every device.
    func delete(_ id: String) async { await change { _ = try await $0.remove(id) } }

    private func change(_ operation: (AgendaStore) async throws -> Void) async {
        guard let store else { return }
        failure = nil
        do { try await operation(store) } catch { failure = error.localizedDescription }
        await refresh()
    }

    private func rebuild() {
        let now = Date.now
        var next = Groups()
        let asking = Set(work.approvals.lazy.filter { $0.state == .pending }.compactMap(\.taskID))
        let tasks = Dictionary(work.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for approval in work.approvals where approval.state == .pending {
            next.needsYou.append(Item(id: "approval-" + approval.id, title: approval.taskTitle ?? approval.summary, detail: approval.summary, onMac: approval.taskID != nil, task: approval.taskID.flatMap { tasks[$0] }, approval: approval))
        }
        for item in agenda {
            if item.kind == .watch { next.watching.append(item) }
            // A live reminder that has gone off waits for Done here, the way the Mac keeps it due until it is answered.
            else if item.isDue(at: now) { next.needsYou.append(Item(id: "agenda-" + item.id, title: item.title, detail: String(item.note.prefix(Self.detailLimit)), onMac: false, reminder: item)) }
            else { next.scheduled.append(item) }
        }
        for task in work.tasks {
            let item = Item(id: task.id, title: task.title, detail: task.report.flatMap { $0.isEmpty ? nil : $0 } ?? task.progress, onMac: true, task: task)
            switch task.state {
            case .needsInput: next.needsYou.append(item)
            case .needsApproval: if !asking.contains(task.id) { next.needsYou.append(item) }
            case .running, .claimed, .requested: next.inFlight.append(item)
            case .waiting: next.waiting.append(item)
            case .done, .failed, .cancelled: if next.recentlyDone.count < Self.doneLimit { next.recentlyDone.append(item) }
            }
        }
        if next != groups { groups = next }
    }
}
