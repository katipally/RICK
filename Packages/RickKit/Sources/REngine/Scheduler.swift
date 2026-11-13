import Foundation
import RChat
import RHome
import RStore
import RTools

/// Fires routines and ends waits, in code. A tick that finds nothing due is two indexed reads and no model call.
///
/// Time is read from `host.now` on every tick and nothing is trusted from the last one, so sleep, wake and a changed clock or zone need no special path:
/// a routine that came due while Rick was off or asleep runs once or is skipped, by its own policy, and never once per missed time.
///
/// The loop sleeps until the earliest routine, wait or reminder comes due, and wakes early on `nudge`, which every schedule change, wake and clock or zone change sends. An overdue item that could not run yet
/// (the concurrency limit, or a wait whose task is still running) is tried again every `retryNap`. `longestNap` bounds a nap as a safety net, and with nothing scheduled the loop sleeps `idleNap`.
/// Naps carry timer leeway so the system can fold the wake into others.
actor Scheduler {
    static let maxConcurrent = 3
    static let retryNap: TimeInterval = 5
    static let longestNap: TimeInterval = 600
    static let idleNap: TimeInterval = 3600
    private let host: EngineHost
    private let launch: @Sendable (Routine) async throws -> TaskID
    private let resume: @Sendable (TaskID, String) async -> Void
    /// Whether the engine's shared limit has a slot left, since routine runs, background tasks and crew helpers count together.
    private let hasRoom: @Sendable () async -> Bool
    private var lastTick: Date?
    private var ticking = false
    private var napping: Task<Void, Never>?
    private var nudged = false

    init(host: EngineHost, launch: @escaping @Sendable (Routine) async throws -> TaskID, resume: @escaping @Sendable (TaskID, String) async -> Void, hasRoom: @escaping @Sendable () async -> Bool = { true }) {
        self.host = host; self.launch = launch; self.resume = resume; self.hasRoom = hasRoom
    }

    /// Leftovers of a process that quit mid-claim: runs that never got a task, and waits whose task ended.
    func recover() async {
        do { try await host.routines?.reconcile() } catch { RickLog.error("Could not reconcile routine runs: \(error.localizedDescription)") }
        do { try await host.waits?.reconcile(now: host.now()) } catch { RickLog.error("Could not reconcile waits: \(error.localizedDescription)") }
    }

    func run() async {
        await recover()
        let observer = NotificationCenter.default.addObserver(forName: .rickScheduleChanged, object: nil, queue: nil) { [weak self] _ in Task { await self?.nudge() } }
        defer { NotificationCenter.default.removeObserver(observer) }
        while !Task.isCancelled {
            nudged = false
            await tick()
            await nap(for: await delayUntilNextDue())
        }
    }

    /// Ends the current nap, or skips the next one, so the loop plans again. Safe to call at any time.
    func nudge() {
        nudged = true
        napping?.cancel()
    }

    private func nap(for delay: Duration) async {
        guard !nudged, !Task.isCancelled else { return }
        let sleeper = Task { _ = try? await Task.sleep(for: delay, tolerance: min(delay / 10, .seconds(2))) }
        napping = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        napping = nil
    }

    /// O(log n) on the routine and reminder indexes plus O(pending waits), at most `WaitStore.total`.
    private func delayUntilNextDue() async -> Duration {
        let routine = try? await host.routines?.nextDue(), wait = try? await host.waits?.nextDue(), reminder = try? await host.reminders?.nextDue()
        guard let next = [routine, wait, reminder].compactMap({ $0 }).min() else { return .seconds(Self.idleNap) }
        let until = next.timeIntervalSince(host.now())
        return .seconds(min(until > 0 ? until : Self.retryNap, Self.longestNap))
    }

    func tick() async {
        guard !ticking else { return }
        ticking = true
        let span = Perf.begin(.schedulerTick)
        defer { ticking = false; Perf.end(span) }
        let now = host.now(), zone = host.systemZone()
        if let routines = host.routines {
            do {
                if let last = lastTick, now < last { try await routines.reanchor(now: now, system: zone) }
                try await routines.rezone(now: now, system: zone)
                lastTick = now
                for routine in try await routines.due(now: now) { try await fire(routine, routines, now: now, zone: zone) }
            } catch { RickLog.error("Routine tick failed: \(error.localizedDescription)") }
        }
        if let waits = host.waits {
            do { for wait in try await waits.due(now: now) { try await settle(wait, waits, now: now) } } catch { RickLog.error("Wait tick failed: \(error.localizedDescription)") }
        }
        if let reminders = host.reminders {
            do {
                let due = try await reminders.claimDue(now: now)
                if !due.isEmpty { await host.fireReminders(due, now) }
            } catch { RickLog.error("Reminder tick failed: \(error.localizedDescription)") }
        }
    }

    private func fire(_ routine: Routine, _ store: RoutineStore, now: Date, zone: TimeZone) async throws {
        guard let slot = routine.nextAt else { return }
        let next = routine.schedule.next(after: now, in: routine.timeZone(system: zone))
        func claim(_ kind: RoutineRun.Kind, _ note: String, checkState: String? = nil) async throws -> Int64? {
            try await store.settle(routine.id, slot: slot, next: next, kind: kind, note: note, checkState: checkState, now: now)
        }
        let late = now.timeIntervalSince(slot) > Routine.grace
        let clock = Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: routine.timeZone(system: zone))
        if late, routine.missed == .skip { _ = try await claim(.skipped, "Skipped: Rick was off or asleep at \(slot.formatted(clock))."); return }
        if try await store.isRunning(routine.id) { _ = try await claim(.skipped, "Skipped: the previous run was still going."); return }
        var changed: String?
        if let check = routine.check {
            let seen: String
            switch await reading(check, now: now) {
            case .unavailable(let why): _ = try await claim(.quiet, why); return
            case .state(let state): seen = state
            }
            let before = try await store.checkState(routine.id)
            if seen == before { _ = try await claim(.quiet, RoutineRun.nothingChanged); return }
            if before == nil { _ = try await claim(.quiet, "Watching from now.", checkState: seen); return }
            changed = seen
        }
        guard try await store.runningCount() < Self.maxConcurrent, await hasRoom() else { return }
        guard let run = try await claim(.ran, late ? "Ran late: Rick was off or asleep at \(slot.formatted(clock))." : "", checkState: changed) else { return }
        do { try await store.attach(run, task: try await launch(routine)) }
        catch { try await store.attach(run, task: nil, failure: "Could not start: \(error.localizedDescription)") }
    }

    private func reading(_ check: RoutineCheck, now: Date) async -> RoutineProbe.Reading {
        switch check {
        case .fileChanged(let path): return .state(FileFingerprint.of(path))
        case .calendarChanged(let hours): return await host.routineProbe.calendar(hours: hours, now: now)
        case .taskFinished:
            do { return .state(try await host.store.lastFinished(excluding: Routine.origin).map { String($0.timeIntervalSince1970) } ?? "none") }
            catch { return .unavailable("Rick's tasks could not be read: \(error.localizedDescription)") }
        }
    }

    private func settle(_ wait: WaitRecord, _ store: WaitStore, now: Date) async throws {
        let outcome: (WaitState, String)?
        let spec = try? JSONDecoder().decode(WaitSpec.self, from: Data(wait.spec.utf8))
        let isFollowUp = wait.summary.hasPrefix(ScheduleService.followUpSummary)
        if let spec, spec.kind == .time, let until = spec.until, now >= until {
            outcome = (.met, "The time has come." + (spec.text.map { " Your note to yourself: \($0)" } ?? "") + (isFollowUp ? " " + FollowUpReply.instruction : ""))
        } else if now >= wait.deadlineAt {
            outcome = (.timedOut, "It did not happen within \(max(Int(wait.deadlineAt.timeIntervalSince(wait.createdAt) / 3600), 1)) hours.")
        } else if let spec {
            let base = spec.kind == .time ? max(Int((spec.until?.timeIntervalSince(now) ?? 0).rounded(.up)), WaitProbe.localEvery) : WaitProbe.interval(spec.kind)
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
        if isFollowUp, state == .met { await host.followUpResumed(wait.taskID, spec?.text ?? "") }
        await resume(wait.taskID, "[The wait you set for \(wait.summary) ended. \(text)]")
    }
}
