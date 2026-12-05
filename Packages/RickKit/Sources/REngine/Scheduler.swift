import Foundation
import RChat
import RHome
import RStore
import RTools

/// Why a watch should not run now.
public enum RunSkip: String, Sendable { case quietHours, notIdle }

/// Fires agenda items and ends waits, in code. A reminder or timer is surfaced, a follow-up continues the task that set it, and a watch runs as a task. A tick that finds nothing due is a few indexed reads and no model call.
///
/// Time is read from `host.now` on every tick and nothing is trusted from the last one, so sleep, wake and a changed clock or zone need no special path:
/// an item that came due while Rick was off or asleep fires once, and its next time comes from now.
///
/// The loop sleeps until the earliest item or wait comes due, and wakes early on `nudge`, which every schedule change, wake and clock or zone change sends. An overdue item that could not run yet
/// (the concurrency limit, a follow-up whose chat is still answering, or a wait whose task is still running) is tried again after `retryNap`, doubling up to `retryCeiling` while it stays blocked.
/// `longestNap` bounds a nap as a safety net, and with nothing scheduled the loop sleeps `idleNap`. Naps carry timer leeway so the system can fold the wake into others.
actor Scheduler {
    static let maxConcurrent = 3
    static let duePage = 50
    static let retryNap: TimeInterval = 5
    static let retryCeiling: TimeInterval = 30
    static let longestNap: TimeInterval = 600
    static let idleNap: TimeInterval = 3600
    private static let wakeLead: TimeInterval = 45
    private static let wakeMoves: TimeInterval = 60
    private static let activeTasks: Set<TaskStatus> = [.queued, .running, .waiting, .needsApproval, .needsInput, .paused]
    private let host: EngineHost
    private let launch: @Sendable (AgendaItem, AgendaRun) async throws -> TaskID
    private let resume: @Sendable (TaskID, String) async -> Void
    /// Whether the engine's shared limit has a slot left, since watch runs, background tasks and crew helpers count together.
    private let hasRoom: @Sendable () async -> Bool
    private var ticking = false
    private var napping: Task<Void, Never>?
    private var nudged = false
    private var blockedNaps = 0
    private var wakeAt: Date?

    init(host: EngineHost, launch: @escaping @Sendable (AgendaItem, AgendaRun) async throws -> TaskID, resume: @escaping @Sendable (TaskID, String) async -> Void, hasRoom: @escaping @Sendable () async -> Bool = { true }) {
        self.host = host; self.launch = launch; self.resume = resume; self.hasRoom = hasRoom
    }

    /// Leftovers of a process that quit mid-run: a run whose task is gone is tried once more, and waits whose task ended are closed.
    func recover() async {
        if let agenda = host.agenda {
            do {
                let store = host.store
                for run in try await agenda.recover(now: host.now(), isLive: { task in (try? await store.task(task)).map { Self.activeTasks.contains($0.status) } ?? false }) {
                    guard let item = try await agenda.item(run.itemID) else { continue }
                    var waiting = false
                    if let task = item.taskID { waiting = try await store.task(task)?.status == .waiting }
                    if item.kind == .watch { await start(item, run) }
                    else if item.kind == .followUp, waiting { try await continueFollowUp(item, run: run) }
                    else { try await agenda.finish(run: run.id, state: .skipped, outcome: nil, note: "The chat or task it continues has ended.", costUSD: 0, matter: nil, now: host.now()) }
                }
            } catch { RickLog.error("Could not recover agenda runs: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
        do { try await host.waits?.reconcile(now: host.now()) } catch { RickLog.error("Could not reconcile waits: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
    }

    func run() async {
        await recover()
        let observer = NotificationCenter.default.addObserver(forName: .rickScheduleChanged, object: nil, queue: nil) { [weak self] _ in Task { await self?.nudge() } }
        defer { NotificationCenter.default.removeObserver(observer) }
        while !Task.isCancelled {
            nudged = false
            await tick()
            await planWake()
            await nap(for: await delayUntilNextDue())
        }
    }

    /// Asks the system to wake the Mac just before the next item, so one due while it sleeps fires on time. Only a time more than a minute away from the last one asked is sent. O(log n) on `agenda_due`.
    private func planWake() async {
        let now = host.now()
        let next = try? await host.agenda?.nextDue(after: now)
        let target = next.map { max($0.addingTimeInterval(-Self.wakeLead), now.addingTimeInterval(Self.wakeLead)) }
        switch (target, wakeAt) {
        case (nil, nil): return
        case let (new?, old?) where abs(new.timeIntervalSince(old)) < Self.wakeMoves: return
        default: break
        }
        wakeAt = target
        await host.scheduleWake(target)
    }

    /// Ends the current nap, or skips the next one, so the loop plans again. Safe to call at any time.
    func nudge() {
        nudged = true
        blockedNaps = 0
        napping?.cancel()
    }

    private func nap(for delay: Duration) async {
        guard !nudged, !Task.isCancelled else { return }
        let sleeper = Task { _ = try? await Task.sleep(for: delay, tolerance: min(delay / 10, .seconds(2))) }
        napping = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        napping = nil
    }

    /// O(log n) on `agenda_due` plus O(pending waits), at most `WaitStore.total`. A store that cannot be read is retried on the backoff, not slept on as if nothing were scheduled.
    func delayUntilNextDue() async -> Duration {
        let now = host.now()
        let overdue: Bool, item: Date?, wait: Date?
        do { (overdue, item, wait) = (!(try await host.agenda?.due(at: now, limit: 1) ?? []).isEmpty, try await host.agenda?.nextDue(after: now), try await host.waits?.nextDue()) }
        catch { RickLog.error("Could not read when the next item or wait is due: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]"); return backoff() }
        if overdue { return backoff() }
        guard let next = [item, wait].compactMap({ $0 }).min() else { blockedNaps = 0; return .seconds(Self.idleNap) }
        let until = next.timeIntervalSince(now)
        guard until <= 0 else { blockedNaps = 0; return .seconds(min(until, Self.longestNap)) }
        return backoff()
    }

    private func backoff() -> Duration {
        defer { blockedNaps += 1 }
        return .seconds(min(Self.retryNap * Double(1 << min(blockedNaps, 4)), Self.retryCeiling))
    }

    func tick() async {
        guard !ticking else { return }
        ticking = true
        let span = Perf.begin(.schedulerTick)
        defer { ticking = false; Perf.end(span) }
        let now = host.now()
        if let agenda = host.agenda { await fireDue(agenda, now: now) }
        if let waits = host.waits {
            do { for wait in try await waits.due(now: now) { try await settle(wait, waits, now: now) } } catch { RickLog.error("Wait tick failed: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
    }

    /// Fires what came due, a page at a time, so a Mac that slept for days with thousands due costs one pass. Reminders are handed to the app together, soonest first.
    /// Each item that fires leaves the due set; a page in which none did is all blocked items, which ends the pass for the next tick to try. O(due).
    private func fireDue(_ agenda: AgendaStore, now: Date) async {
        var surfaced: [AgendaItem] = []
        do {
            while case let page = try await agenda.due(at: now, limit: Self.duePage), !page.isEmpty {
                var moved = false
                for item in page {
                    do {
                        switch item.kind {
                        case .reminder, .timer:
                            try await agenda.markNotified(item.id, at: now)
                            surfaced.append(item); moved = true
                        case .followUp: moved = try await followUp(item, agenda, now: now) || moved
                        case .watch: moved = try await watch(item, agenda, now: now) || moved
                        }
                    } catch { RickLog.error("Agenda item \(item.id, privacy: .public) could not fire: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
                }
                if !moved || page.count < Self.duePage { break }
            }
        } catch { RickLog.error("Could not read what is due: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        if !surfaced.isEmpty { await host.fireReminders(surfaced, now) }
    }

    /// Continues the chat or task that set a follow-up once it has parked: one still answering is tried again at the next nap, and one that ended or is gone cannot continue, so the follow-up ends.
    /// Whether the item left the due set.
    private func followUp(_ item: AgendaItem, _ agenda: AgendaStore, now: Date) async throws -> Bool {
        guard let slot = item.nextAt, let task = item.taskID else { _ = try await agenda.setStatus(item.id, .dismissed, now: now); return true }
        switch try await host.store.task(task)?.status {
        case .waiting?: break
        case let status? where Self.activeTasks.contains(status): return false
        default:
            _ = try await agenda.setStatus(item.id, .dismissed, now: now)
            return true
        }
        guard let run = try await agenda.claim(item.id, slot: slot, attempt: 0, now: now) else { return true }
        try await continueFollowUp(item, run: run)
        return true
    }

    private func continueFollowUp(_ item: AgendaItem, run: AgendaRun) async throws {
        guard let task = item.taskID, let agenda = host.agenda else { return }
        try await agenda.started(run: run.id, task: task)
        try await agenda.finish(run: run.id, state: .finished, outcome: nil, note: "", costUSD: 0, matter: nil, now: host.now())
        await host.followUpResumed(task, item.note)
        await resume(task, "[The wait you set for \(AgendaStore.followUpLabel)\(item.title) ended. The time has come. Your note to yourself: \(item.note) \(FollowUpReply.instruction)]")
    }

    /// Runs a watch's slot unless something holds it: the model offline or every slot busy leave it due; quiet hours, a run still going, the spending limit, active hours
    /// or an unchanged check use the slot up without a model call. Whether the item left the due set.
    private func watch(_ item: AgendaItem, _ agenda: AgendaStore, now: Date) async throws -> Bool {
        guard let slot = item.nextAt else { return false }
        if await host.modelOffline() { return false }
        let busy = try await agenda.runs(of: item.id, limit: 1).first.map { $0.state == .claimed || $0.state == .running } ?? false
        if !busy {
            if try await agenda.openRuns() >= Self.maxConcurrent { return false }
            if await !hasRoom() { return false }
        }
        guard let run = try await agenda.claim(item.id, slot: slot, attempt: 0, now: now) else { return true }
        func skip(_ state: AgendaRun.State, _ note: String, outcome: WatchOutcome? = nil) async throws -> Bool {
            try await agenda.finish(run: run.id, state: state, outcome: outcome, note: note, costUSD: 0, matter: nil, now: now)
            return true
        }
        let zone = item.timeZone(system: host.systemZone())
        if let hours = item.activeHours, hours.moving(now, in: zone) > now { return try await skip(.skipped, "Skipped: outside its active hours.") }
        if busy { return try await skip(.skipped, "Skipped: the previous run was still going.") }
        if await host.quietGate() == .quietHours { return try await skip(.skipped, "Skipped: it is quiet hours.") }
        if let spend = host.spend, !spend.allows(.watch(item.id), cap: await host.spendCap(), now: now) { return try await skip(.skipped, "Paused: monthly spending limit") }
        switch await host.watchProbe.read(item.check ?? WatchCheck.none) {
        case .unavailable(let why)?: return try await skip(.quiet, why)
        case .state(let seen)? where seen == item.checkState: return try await skip(.quiet, "Nothing changed.", outcome: .noChange)
        case .state(let seen)?: try await agenda.setCheckState(item.id, seen)
        case nil: break
        }
        await start(item, run)
        return true
    }

    /// Starts a claimed watch run, which ties the run to its task, or records why it could not start.
    private func start(_ item: AgendaItem, _ run: AgendaRun) async {
        guard let agenda = host.agenda else { return }
        do { _ = try await launch(item, run) } catch {
            try? await agenda.finish(run: run.id, state: .skipped, outcome: nil, note: "Could not start: \(error.localizedDescription)", costUSD: 0, matter: nil, now: host.now())
        }
    }

    private func settle(_ wait: WaitRecord, _ store: WaitStore, now: Date) async throws {
        let outcome: (WaitState, String)?
        let spec = try? JSONDecoder().decode(WaitSpec.self, from: Data(wait.spec.utf8))
        if now >= wait.deadlineAt {
            outcome = (.timedOut, "It did not happen within \(max(Int(wait.deadlineAt.timeIntervalSince(wait.createdAt) / 3600), 1)) hours.")
        } else if let spec {
            let base = WaitProbe.interval(spec.kind)
            switch await host.waitProbe.check(spec) {
            case .met(let text): outcome = (.met, text)
            case .pending: try await store.reschedule(wait.id, every: base, failures: 0, now: now); outcome = nil
            case .unreachable:
                let failures = wait.failures + 1
                try await store.reschedule(wait.id, every: min(base << min(failures, 10), WaitStore.slowestCheck), failures: failures, now: now)
                outcome = nil
            }
        } else { outcome = (.cancelled, "The wait could not be read.") }
        guard let (state, text) = outcome, try await store.end(wait.id, state, result: text, now: now) else { return }
        await resume(wait.taskID, "[The wait you set for \(wait.summary) ended. \(text)]")
    }
}
