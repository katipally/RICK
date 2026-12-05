import Foundation
import Observation
import RChat
import RStore

/// What the Tasks inbox shows and does. It follows the task store and the approver, sorts delegated work into what needs the person, what runs, what waits and what ended, and carries the person's
/// answers back: approvals to the approver, answers and stops to the engine, a hold or hand-back to `TaskControl`.
@MainActor @Observable
final class DelegateInbox {
    enum Section: CaseIterable { case needsYou, running, waiting, done }

    struct PlanItem: Identifiable, Equatable {
        enum State { case pending, active, done }
        let id: Int
        let text: String
        let state: State
    }

    /// What a row needs beyond its record, read from the task's events.
    struct Digest: Equatable {
        var cursor: UInt64 = 0
        var plan: [PlanItem] = []
        var options: [String] = []
    }

    /// How many finished tasks load besides every open one.
    static let limit = 50
    private static let armingSeconds = Double(Risk.armingDelay.components.seconds) + Double(Risk.armingDelay.components.attoseconds) / 1e18

    private(set) var records: [TaskRecord] = []
    private(set) var digests: [TaskID: Digest] = [:]
    private(set) var approvals: [PendingApproval] = []
    private(set) var holds: [TaskID: TaskControl.Hold] = [:]
    /// When each waiting task next looks again, for those with a follow-up or a wait.
    private(set) var checks: [TaskID: Date] = [:]
    /// Running tasks that have looked at an app window, so Take over means something.
    private(set) var controllable: Set<TaskID> = []
    /// The task whose detail is open.
    var opened: TaskID?

    @ObservationIgnored private weak var core: RickCore?
    @ObservationIgnored private let store: TaskStore
    @ObservationIgnored private let journal: AgentTaskJournal
    /// When each approval card first appeared on screen, which is when its arming delay starts.
    @ObservationIgnored private var shownAt: [String: Date] = [:]

    init(core: RickCore) {
        self.core = core
        store = core.taskStore
        journal = core.taskJournal
        core.approver.observe { [weak self] _ in self?.syncApprovals() }
        TaskControl.shared.observe { [weak self] in Task { @MainActor in self?.syncControl() } }
        syncApprovals()
        core.backgroundTasks.onStarted?()
    }

    // MARK: Sorting

    func section(of record: TaskRecord) -> Section {
        if !approvals(for: record.id).isEmpty || holds[record.id]?.reason == .hand { return .needsYou }
        switch record.status {
        case .queued, .running, .needsApproval, .paused: return .running
        case .waiting: return .waiting
        case .needsInput: return .needsYou
        case .completed, .failed, .cancelled: return .done
        }
    }

    /// A crew's helpers show inside the crew's row, not as rows of their own.
    func rows(_ section: Section) -> [TaskRecord] { records.filter { $0.role == nil && self.section(of: $0) == section } }

    func workers(of crew: TaskRecord) -> [TaskRecord] { records.filter { $0.parentID == crew.id && $0.role != nil }.sorted { $0.createdAt < $1.createdAt } }

    func approvals(for id: TaskID) -> [PendingApproval] { approvals.filter { ($0.request.parentTaskID ?? $0.request.taskID) == id } }

    func question(of record: TaskRecord) -> String? { BackgroundSummary(record).question }

    func digest(_ id: TaskID) -> Digest { digests[id] ?? Digest() }

    func isActive(_ record: TaskRecord) -> Bool { section(of: record) != .done }

    /// Whether Resume applies: the task is not working and did not complete. A parked wait continues by itself.
    func canResume(_ record: TaskRecord) -> Bool { !record.status.isWorking && record.status != .completed && record.status != .waiting && record.origin != TaskRecord.crewOrigin && record.role == nil }

    /// The approval's Approve button stays off for a moment on a high-stakes card, as on every other surface.
    func armed(_ approval: PendingApproval, now: Date = .now) -> Bool {
        !approval.request.risk.isHighStakes || now.timeIntervalSince(shownAt[approval.id] ?? now) >= Self.armingSeconds
    }

    func markShown(_ approval: PendingApproval) { shownAt[approval.id] = shownAt[approval.id] ?? .now }

    // MARK: Loading

    /// One pass: every open task and the newest finished ones, their crews' helpers, then the events of each task that has new ones. O(records + helpers + new events), three queries before the events.
    func refresh() async {
        guard let recent = try? await journal.list(limit: Self.limit), !Task.isCancelled else { return }
        // A crew's helpers may be older than the newest rows, so they come in one query for every crew shown.
        let crews = recent.filter { $0.origin == TaskRecord.crewOrigin }.map(\.id), known = Set(recent.map(\.id))
        let latest = recent + (crews.isEmpty ? [] : ((try? await store.workers(ofAny: crews)) ?? []).filter { !known.contains($0.id) })
        if records != latest { records = latest }
        let parked = latest.filter { $0.status == .waiting }.map(\.id)
        var due: [TaskID: Date] = [:]
        if !parked.isEmpty, let found = try? await core?.waitStore.nextChecks(of: parked) { due = found }
        if checks != due { checks = due }
        syncControl()
        syncApprovals()
        for record in latest where digests[record.id]?.cursor ?? 0 < record.lastSeq {
            var digest = digests[record.id] ?? Digest()
            while !Task.isCancelled, let page = try? await store.events(of: record.id, since: digest.cursor, limit: 500), !page.events.isEmpty {
                Self.apply(page.events, to: &digest)
                if page.events.count < 500 { break }
            }
            digests[record.id] = digest
        }
        let ids = Set(latest.map(\.id))
        if !digests.keys.allSatisfy(ids.contains) { digests = digests.filter { ids.contains($0.key) } }
    }

    /// The task's newest events, oldest first, for the detail view: the last `limit` when `since` is nil, else only those after it.
    func events(of id: TaskID, since: UInt64? = nil, limit: Int = 200) async -> [EventEnvelope] {
        let page = if let since { try? await store.events(of: id, since: since, limit: limit) } else { try? await store.newestEvents(of: id, limit: limit) }
        return page?.events ?? []
    }

    private static func apply(_ events: [EventEnvelope], to digest: inout Digest) {
        for envelope in events {
            digest.cursor = max(digest.cursor, envelope.seq)
            switch envelope.event {
            case .toolDetail(_, let name, _, let result, _) where name == UpdatePlanArguments.toolName:
                let steps = planItems(result)
                if !steps.isEmpty { digest.plan = steps }
            case .question(_, _, let choices):
                digest.options = choices
            default: break
            }
        }
    }

    /// The model's checklist from the `update_plan` result: `[x]` done, `[>]` in progress, `[ ]` to do.
    static func planItems(_ result: String) -> [PlanItem] {
        result.split(whereSeparator: \.isNewline).compactMap { line -> (PlanItem.State, String)? in
            let text = line.trimmingCharacters(in: .whitespaces)
            for (mark, state) in [("[x]", PlanItem.State.done), ("[>]", .active), ("[ ]", .pending)] where text.hasPrefix(mark) {
                return (state, text.dropFirst(mark.count).trimmingCharacters(in: .whitespaces))
            }
            return nil
        }.enumerated().map { PlanItem(id: $0.offset, text: $0.element.1, state: $0.element.0) }
    }

    private func syncApprovals() {
        guard let core else { return }
        let waiting = core.approver.pending
        shownAt = shownAt.filter { key, _ in waiting.contains { $0.id == key } }
        if approvals != waiting { approvals = waiting }
    }

    private func syncControl() {
        var latest: [TaskID: TaskControl.Hold] = [:], able: Set<TaskID> = []
        for record in records where record.status.isWorking {
            if let hold = TaskControl.shared.hold(for: record.id) { latest[record.id] = hold }
            if TaskControl.shared.canHold(record.id) { able.insert(record.id) }
        }
        for (id, hold) in latest where holds[id] == nil {
            note(id, hold.reason == .person ? "You took control. Rick pauses after its current step." : "You used the keyboard or mouse, so Rick paused.")
        }
        for id in holds.keys where latest[id] == nil && TaskControl.shared.hold(for: id) == nil && records.first(where: { $0.id == id })?.status.isWorking == true {
            note(id, "Control handed back. Rick looks again before it acts.")
        }
        if holds != latest { holds = latest }
        if controllable != able { controllable = able }
    }

    private func note(_ id: TaskID, _ text: String) {
        Task { [store] in _ = try? await store.update(id) { _ in [.notice(text: text)] } }
    }

    // MARK: Actions

    func answer(_ approval: PendingApproval, _ decision: ApprovalDecision) {
        core?.approver.answer(approval.id, decision, by: .notch)
    }

    func reply(_ id: TaskID, _ text: String) { core?.backgroundTasks.answer(id, text: text) }

    func stop(_ id: TaskID) async throws {
        if core?.stopChatTurn?(id) == true { return await refresh() }
        guard let delegate = core?.delegate else { throw ChatError.unavailable(String(localized: "Rick is still starting. Try again in a moment.")) }
        try await delegate.stop(id)
        await refresh()
    }

    func resume(_ id: TaskID) async throws {
        guard let delegate = core?.delegate else { throw ChatError.unavailable(String(localized: "Rick is still starting. Try again in a moment.")) }
        try await delegate.resume(id)
        await refresh()
    }

    func takeOver(_ id: TaskID) { TaskControl.shared.pause(id, .person) }
    /// An iPhone that holds control gives it up first, so the task does not drive beside it.
    func handBack(_ id: TaskID) {
        core?.phone?.takeBack()
        TaskControl.shared.release(id)
    }
}
