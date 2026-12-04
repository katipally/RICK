import Foundation
import RHome
import RPhone
import RStore

/// Everything that runs or waits for the person, in the five groups the Routines page shows: Mac tasks and approvals from the work snapshot, routines from the routine store.
@MainActor @Observable
final class RoutinesModel {
    struct Item: Identifiable, Equatable {
        let id: String
        var title: String
        var detail: String
        var onMac: Bool
        var task: MacTaskView?
        var approval: ApprovalView?
        var routine: Routine?
    }

    struct Groups: Equatable {
        var needsYou: [Item] = []
        var inFlight: [Item] = []
        var waiting: [Item] = []
        var scheduled: [Routine] = []
        var recentlyDone: [Item] = []
    }

    private(set) var groups = Groups()
    /// Why the last change did not go through, in words the person can read. Cleared by the next one.
    private(set) var failure: String?

    @ObservationIgnored private var store: RoutineStore?
    @ObservationIgnored private var work = MacWorkSnapshot()
    @ObservationIgnored private var due: [Routine] = []
    @ObservationIgnored private var upcoming: [Routine] = []
    @ObservationIgnored private var coalescing: Task<Void, Never>?

    private static let pageLimit = 50, doneLimit = 20, detailLimit = 160
    private static let coalesce = Duration.milliseconds(500)

    func attach(_ store: RoutineStore) { self.store = store }

    /// Rebuilds from a new work snapshot. O(T + A) for the tasks and approvals in it, at most 60 tasks.
    func apply(_ snapshot: MacWorkSnapshot) {
        work = snapshot
        rebuild()
    }

    /// Reads the due and upcoming routines, 50 each: `page(.due)` is O(log n + due) and `page(.upcoming)` O(log n + limit) on `routines_live`.
    func refresh() async {
        guard let store else { return }
        async let soon = store.page(.due, limit: Self.pageLimit)
        async let later = store.page(.upcoming, limit: Self.pageLimit)
        do { (due, upcoming) = try await (soon, later) } catch { RickLog.error("Routines could not be read: \(error.localizedDescription)") }
        rebuild()
    }

    /// A routine changed here or came from iCloud. One refresh for a burst.
    func scheduleChanged() {
        coalescing?.cancel()
        coalescing = Task { [self] in
            guard (try? await Task.sleep(for: Self.coalesce)) != nil else { return }
            await refresh()
        }
    }

    func setEnabled(_ id: String, _ on: Bool) async { await change { try await $0.setEnabled(id, on) } }
    /// Asks the Mac, which owns the routine's schedule, to run it once now. It starts when the Mac is awake and has the request.
    func runNow(_ id: String) async { await change { try await $0.requestRun(id) } }
    /// Removes the routine everywhere. A run still going on the Mac is stopped by the Mac when the delete reaches it.
    func delete(_ id: String) async { await change { try await $0.remove(id) } }
    /// Whether the routine was saved. A refusal says why in `failure`.
    func add(_ draft: RoutineDraft) async -> Bool { await change { _ = try await $0.add(draft) } }
    func update(_ id: String, _ draft: RoutineDraft) async -> Bool { await change { _ = try await $0.update(id, draft) } }
    func markRead(_ id: String) async { try? await store?.markRead(routine: id) }

    /// The shell commands of a routine file exactly as written, for showing them whole. Empty for a row with no file or a file that does not parse. O(file bytes).
    func shellCommands(of routine: Routine) async -> [String] {
        guard let file = routine.file, let text = try? await store?.fileText(of: routine.id), case .success(let parsed) = RoutineFile.parse(text, fileName: file.summary.fileName, kind: file.summary.kind) else { return [] }
        return parsed.shellCommands
    }

    func runs(of id: String) async -> [RoutineRun] { (try? await store?.runs(of: id)) ?? [] }
    func routine(_ id: String) async -> Routine? { try? await store?.routine(id) }

    @discardableResult
    private func change(_ operation: (RoutineStore) async throws -> Void) async -> Bool {
        guard let store else { return false }
        failure = nil
        var saved = true
        do { try await operation(store) } catch { failure = error.localizedDescription; saved = false }
        await refresh()
        return saved
    }

    private func rebuild() {
        var next = Groups(scheduled: upcoming)
        let asking = Set(work.approvals.lazy.filter { $0.state == .pending }.compactMap(\.taskID))
        let tasks = Dictionary(work.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for approval in work.approvals where approval.state == .pending {
            next.needsYou.append(Item(id: "approval-" + approval.id, title: approval.taskTitle ?? approval.summary, detail: approval.summary, onMac: approval.taskID != nil, task: approval.taskID.flatMap { tasks[$0] }, approval: approval))
        }
        for routine in due {
            next.needsYou.append(Item(id: "routine-" + routine.id, title: routine.name, detail: String(routine.prompt.prefix(Self.detailLimit)), onMac: false, routine: routine))
        }
        for task in work.tasks {
            let item = Item(id: task.id, title: task.title, detail: task.report.flatMap { $0.isEmpty ? nil : $0 } ?? task.progress, onMac: true, task: task)
            switch task.state {
            case .needsInput: next.needsYou.append(item)
            case .needsApproval: if !asking.contains(task.id) { next.needsYou.append(item) }
            case .running, .claimed: next.inFlight.append(item)
            case .requested: if task.queued { next.waiting.append(item) } else { next.inFlight.append(item) }
            case .waiting: next.waiting.append(item)
            case .done, .failed, .cancelled: if next.recentlyDone.count < Self.doneLimit { next.recentlyDone.append(item) }
            }
        }
        if next != groups { groups = next }
    }
}
