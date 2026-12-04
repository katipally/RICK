import Foundation
import RChat
import RHome
import RStore
import RTools

/// What a trigger found and passed into a run. Its text came from outside, so the run is told it is data.
struct RunContext: Sendable, Equatable {
    let source: String
    let text: String
}

/// What the scheduler hands the engine besides the routine: the trigger's context and which try this is.
struct RunDetails: Sendable, Equatable {
    var context: RunContext?
    var attempt = 0
    /// The claimed run row, which a run with steps keeps its progress under.
    var run: Int64?
    /// What a due heartbeat slot runs, in place of the routine's own prompt.
    var heartbeat: HeartbeatRun?
}

/// Fires routines and ends waits, in code. A routine is a reminder, a prompt to run or a follow-up to continue, by its action. A tick that finds nothing due is a few indexed reads and no model call.
///
/// Time is read from `host.now` on every tick and nothing is trusted from the last one, so sleep, wake and a changed clock or zone need no special path:
/// a routine that came due while Rick was off or asleep runs once or is skipped, by its own policy, and never once per missed time.
///
/// The loop sleeps until the earliest routine or wait comes due, and wakes early on `nudge`, which every schedule change, wake and clock or zone change sends. An overdue item that could not run yet
/// (the concurrency limit, a follow-up whose chat is still answering, or a wait whose task is still running) is tried again after `retryNap`, doubling up to `retryCeiling` while it stays blocked.
/// `longestNap` bounds a nap as a safety net, and with nothing scheduled the loop sleeps `idleNap`.
/// Naps carry timer leeway so the system can fold the wake into others.
actor Scheduler {
    static let maxConcurrent = 3
    static let reminderPage = 50
    static let retryNap: TimeInterval = 5
    static let retryCeiling: TimeInterval = 30
    static let longestNap: TimeInterval = 600
    static let idleNap: TimeInterval = 3600
    private let host: EngineHost
    private let launch: @Sendable (Routine, RunDetails) async throws -> TaskID
    private let resume: @Sendable (TaskID, String) async -> Void
    /// Whether the engine's shared limit has a slot left, since routine runs, background tasks and crew helpers count together.
    private let hasRoom: @Sendable () async -> Bool
    private var lastTick: Date?
    private var ticking = false
    private var napping: Task<Void, Never>?
    private var nudged = false
    private var blockedNaps = 0
    /// Routines held back while the model was offline, so the run they get when it returns is neither skipped as missed nor blamed on Rick being off. The store keeps the same mark across a relaunch; this saves writing it on every tick.
    private var heldOffline: Set<String> = []
    /// A check's reading, kept for the slot it was taken for, so a routine that waits for a free slot reads its mail or calendar once, not on every retry.
    private var readings: [String: (slot: Date, reading: RoutineProbe.Reading)] = [:]
    /// Why a due routine has not run yet, so a skip after a long wait names the wait and not the Mac being off.
    private var deferral: [String: RunSkip] = [:]
    private var wakeAt: Date?
    private let heartbeat: Heartbeat?
    private static let wakeLead: TimeInterval = 45
    private static let wakeMoves: TimeInterval = 60
    private static let maxCaughtUp = 50

    init(host: EngineHost, launch: @escaping @Sendable (Routine, RunDetails) async throws -> TaskID, resume: @escaping @Sendable (TaskID, String) async -> Void, hasRoom: @escaping @Sendable () async -> Bool = { true }) {
        self.host = host; self.launch = launch; self.resume = resume; self.hasRoom = hasRoom
        heartbeat = host.routineFiles.flatMap { files in host.heartbeatStore.map { store in
            Heartbeat(load: { try await files.load(RoutineFiles.heartbeatID) }, lastRun: { try await store.lastRun(of: $0) }, quiet: host.goalGate)
        } }
    }

    /// Leftovers of a process that quit mid-claim: runs that never got a task, and waits whose task ended.
    func recover() async {
        do { try await host.routines?.reconcile(now: host.now()) } catch { RickLog.error("Could not reconcile routine runs: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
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

    /// Asks the system to wake the Mac just before the next routine that needs it, so one due while it sleeps runs on time. Only a time more than a minute away from the last one asked is sent. O(log n) amortized on `routines_due`, plus the heartbeat's own O(tasks).
    private func planWake() async {
        let now = host.now()
        let next = [try? await host.routines?.nextWake(after: now), await heartbeatWake(after: now)].compactMap { $0 }.min()
        let target = next.map { max($0.addingTimeInterval(-Self.wakeLead), now.addingTimeInterval(Self.wakeLead)) }
        switch (target, wakeAt) {
        case (nil, nil): return
        case let (new?, old?) where abs(new.timeIntervalSince(old)) < Self.wakeMoves: return
        default: break
        }
        wakeAt = target
        await host.scheduleWake(target)
    }

    /// The slot at which a due heartbeat should wake the Mac, nil when it is off, may not wake the Mac (`wake: false`), is empty or has nothing due soon.
    private func heartbeatWake(after now: Date) async -> Date? {
        guard let heartbeat, let row = try? await host.routines?.routine(RoutineFiles.heartbeatID), row.enabled, row.status == .open, row.options.wake, let at = row.nextAt, case .every(let seconds) = row.schedule else { return nil }
        return await heartbeat.wake(after: now, nextAt: at, every: seconds, zone: row.timeZone(system: host.systemZone()))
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

    /// O(log n) on the routine index plus O(pending waits), at most `WaitStore.total`. A store that cannot be read is retried on the backoff, not slept on as if nothing were scheduled.
    func delayUntilNextDue() async -> Duration {
        let routine: Date?, wait: Date?
        do { (routine, wait) = (try await host.routines?.nextDue(), try await host.waits?.nextDue()) }
        catch { RickLog.error("Could not read when the next routine or wait is due: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]"); return backoff() }
        guard let next = [routine, wait].compactMap({ $0 }).min() else { blockedNaps = 0; return .seconds(Self.idleNap) }
        let until = next.timeIntervalSince(host.now())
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
        let now = host.now(), zone = host.systemZone()
        if let routines = host.routines {
            do {
                if let last = lastTick, now < last { try await routines.reanchor(now: now, system: zone) }
                try await routines.rezone(now: now, system: zone)
                lastTick = now
                await surfaceReminders(routines, now: now, zone: zone)
                for routine in try await routines.due(now: now) { _ = await attempt(routine, routines, now: now, zone: zone) }
            } catch { RickLog.error("Routine tick failed: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
        if let waits = host.waits {
            do { for wait in try await waits.due(now: now) { try await settle(wait, waits, now: now) } } catch { RickLog.error("Wait tick failed: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
    }

    /// Claims every reminder that came due, a page at a time so a Mac that slept for days with thousands due costs one pass, and hands them to the app together, soonest first.
    /// Each claim moves its reminder out of the due set, so the loop ends, except a reminder that failed to claim: it stays due, so a page with one ends the pass and the next tick tries it again.
    /// What was claimed is always handed over, even when a later claim or read failed. O(due).
    private func surfaceReminders(_ store: RoutineStore, now: Date, zone: TimeZone) async {
        var surfaced: [Routine] = []
        do {
            pages: while case let page = try await store.dueReminders(now: now, limit: Self.reminderPage), !page.isEmpty {
                var failed = false
                for routine in page {
                    if let shown = await attempt(routine, store, now: now, zone: zone) { if shown { surfaced.append(routine) } } else { failed = true }
                }
                if failed || page.count < Self.reminderPage { break pages }
            }
        } catch { RickLog.error("Could not read the reminders that are due: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        if !surfaced.isEmpty { await host.fireReminders(surfaced, now) }
    }

    /// `fire`, with a failure logged and kept to this routine, so one bad row never stops the others. Nil when it failed.
    private func attempt(_ routine: Routine, _ store: RoutineStore, now: Date, zone: TimeZone) async -> Bool? {
        do { return try await fire(routine, store, now: now, zone: zone) }
        catch { RickLog.error("Routine \(routine.id, privacy: .public) could not fire: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]"); return nil }
    }

    /// Whether the routine was a reminder that is now to be shown.
    private func fire(_ routine: Routine, _ store: RoutineStore, now: Date, zone: TimeZone) async throws -> Bool {
        guard let slot = routine.nextAt else { return false }
        // A run that needs the model stays due while the model is offline, as one waiting for a slot does, and runs on the nudge when the network returns. Activity lists it as due meanwhile. A reminder needs no model.
        if routine.action != .remind, await host.modelOffline() {
            if heldOffline.insert(routine.id).inserted { try await store.holdOffline(routine.id) }
            return false
        }
        let next = routine.retryAttempt > 0 ? routine.retryNext : routine.schedule.next(after: now, slot: slot, in: routine.timeZone(system: zone))
        func claim(_ kind: RoutineRun.Kind, _ note: String, skip: RunSkip? = nil, triggerKey: String? = nil, checkState: String? = nil) async throws -> Int64? {
            defer { heldOffline.remove(routine.id); readings[routine.id] = nil; deferral[routine.id] = nil }
            return try await store.settle(routine.id, slot: slot, next: next, kind: kind, note: note, skip: skip, triggerKey: triggerKey, checkState: checkState, now: now)
        }
        var held = heldOffline.contains(routine.id)
        if !held { held = try await store.isHeldOffline(routine.id) }
        let late = now.timeIntervalSince(slot) > Routine.grace
        let clock = Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: routine.timeZone(system: zone))
        let beat = routine.id == RoutineFiles.heartbeatID
        if late, !held, routine.missed == .skip, !beat {
            let why = deferral[routine.id] ?? .macAsleep
            _ = try await claim(.skipped, why == .capacity ? "Skipped: every slot for background work stayed busy past \(slot.formatted(clock))." : "Skipped: Rick was off or asleep at \(slot.formatted(clock)).", skip: why)
            return false
        }
        if routine.action == .remind { return try await claim(.ran, late ? "Late: Rick was off or asleep at \(slot.formatted(clock))." : "") != nil }
        if let task = routine.taskID { try await continueFollowUp(routine, task: task, claim: { kind, note, state in try await claim(kind, note, checkState: state) }); return false }
        if try await store.isRunning(routine.id) { _ = try await claim(.skipped, "Skipped: the previous run was still going.", skip: .previousRunning); return false }
        var pulse: HeartbeatRun?
        if beat, let heartbeat {
            switch await heartbeat.decide(now: now, in: routine.timeZone(system: zone)) {
            case .skip(let why, let note): _ = try await claim(.skipped, note, skip: why); return false
            case .quiet(let note): _ = try await claim(.quiet, note); return false
            case .run(let due): pulse = due
            }
        }
        if routine.options.goalID != nil, let why = await host.goalGate() {
            _ = try await claim(.skipped, why == .quietHours ? "Skipped: it is quiet hours, so goal work waits." : "Skipped: you are busy, so goal work waits.", skip: why)
            return false
        }
        var changed: String?, context: RunContext?, key: String?
        if let check = routine.check {
            let seen: String, detail: String?
            let cached = readings[routine.id].flatMap { $0.slot == slot ? $0.reading : nil }
            let result: RoutineProbe.Reading
            if let cached { result = cached } else { result = await reading(check, now: now); readings[routine.id] = (slot, result) }
            switch result {
            case .unavailable(let why): _ = try await claim(.quiet, why); return false
            case .state(let state): (seen, detail) = (state, nil)
            case .found(let state, let found): (seen, detail) = (state, found)
            }
            let before = try await store.checkState(routine.id)
            let lead: Bool = { if case .calendarLead = check { true } else { false } }()
            if seen == before { _ = try await claim(.quiet, RoutineRun.nothingChanged); return false }
            if lead, seen == RoutineProbe.leadNone { _ = try await claim(.quiet, RoutineRun.nothingChanged, checkState: seen); return false }
            if before == nil, !lead { _ = try await claim(.quiet, "Watching from now.", checkState: seen); return false }
            changed = seen
            let said = if let detail { detail } else { await fresh(check, since: before) }
            context = said.map { RunContext(source: check.kind, text: String($0.prefix(RoutineProbe.maxContext))) }
            // Only a check that hands its finding to the run needs the idempotency key; a file or calendar state can come round again and must run again.
            if context != nil { key = "\(check.kind):\(seen)" }
        }
        guard try await store.runningCount() < Self.maxConcurrent, await hasRoom() else { deferral[routine.id] = .capacity; return false }
        let missedCount = late && !held ? missed(routine, since: slot, now: now, zone: zone) : 0
        let lateNote = held ? "Ran late: it waited for the network, which was down at \(slot.formatted(clock))."
            : late ? (missedCount > 1 ? "Caught up: Rick was off or asleep for \(missedCount >= Self.maxCaughtUp ? "\(Self.maxCaughtUp)+" : "\(missedCount)") runs since \(slot.formatted(clock)). This one stands for the latest." : "Ran late: Rick was off or asleep at \(slot.formatted(clock)).")
            : routine.retryAttempt > 0 ? "Retry \(routine.retryAttempt) of \(routine.options.retries)." : ""
        guard let run = try await claim(.ran, lateNote, triggerKey: key, checkState: changed) else { return false }
        if routine.options.location == .anyDevice, !(await host.confirmSlot(routine.id, slot)) {
            try await store.attach(run, task: nil, failure: "Another device ran this slot.", skip: .otherDevice)
            return false
        }
        let task: TaskID
        do { task = try await launch(routine, RunDetails(context: context, attempt: routine.retryAttempt, run: run, heartbeat: pulse)) } catch { try await store.attach(run, task: nil, failure: "Could not start: \(error.localizedDescription)"); return false }
        try await store.attach(run, task: task)
        return false
    }

    /// How many of the routine's own times fell between `slot` and `now`, counted up to the cap. O(cap).
    private func missed(_ routine: Routine, since slot: Date, now: Date, zone: TimeZone) -> Int {
        var count = 0, at = slot
        while count < Self.maxCaughtUp, at <= now, let next = routine.schedule.next(after: at, slot: at, in: routine.timeZone(system: zone)), next > at { count += 1; at = next }
        return count
    }

    /// What a mail or messages check found new, read only once the check says it changed.
    private func fresh(_ check: RoutineCheck, since before: String?) async -> String? {
        switch check {
        case .mailChanged(let query): await host.routineProbe.newItems(.mail, query: query, since: before)
        case .messagesChanged(let query): await host.routineProbe.newItems(.messages, query: query, since: before)
        default: nil
        }
    }

    /// Continues the chat or task that set a follow-up. It is claimed once the task has parked: one still answering is tried again at the next nap,
    /// and one that ended or is gone cannot continue, so the follow-up is skipped.
    private func continueFollowUp(_ routine: Routine, task: TaskID, claim: (RoutineRun.Kind, String, String?) async throws -> Int64?) async throws {
        let status = try await host.store.task(task)?.status
        switch status {
        case .waiting: break
        case .queued?, .running?, .needsApproval?, .needsInput?, .paused?: return
        default: _ = try await claim(.skipped, "Skipped: the chat or task it continues has ended.", nil); return
        }
        guard let run = try await claim(.ran, "", nil), let store = host.routines else { return }
        try await store.attach(run, task: task)
        await host.followUpResumed(task, routine.prompt)
        await resume(task, "[The wait you set for \(RoutineStore.followUpLabel)\(routine.name) ended. The time has come. Your note to yourself: \(routine.prompt) \(FollowUpReply.instruction)]")
    }

    private func reading(_ check: RoutineCheck, now: Date) async -> RoutineProbe.Reading {
        switch check {
        case .fileChanged(let path): return .state(FileFingerprint.of(path))
        case .calendarChanged(let hours): return await host.routineProbe.calendar(hours: hours, now: now)
        case .calendarLead(let minutes, let query): return await host.routineProbe.calendarLead(minutes: minutes, query: query, now: now)
        case .mailChanged(let query): return await host.routineProbe.personal(.mail, query: query)
        case .messagesChanged(let query): return await host.routineProbe.personal(.messages, query: query)
        case .taskFinished:
            do { return .state(try await host.store.lastFinished(excluding: Routine.origin).map { String($0.timeIntervalSince1970) } ?? "none") }
            catch { return .unavailable("Rick's tasks could not be read: \(error.localizedDescription)") }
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
