import Foundation
import RChat
import RHome
import RStore
import RTools

/// Fires routines and ends waits, in code. A tick that finds nothing due is two indexed reads and no model call.
///
/// Time is read from `host.now` on every tick and nothing is trusted from the last one, so sleep, wake and a changed clock or zone need no special path:
/// a routine that came due while Rick was off or asleep runs once or is skipped, by its own policy, and never once per missed time.
actor Scheduler {
    static let maxConcurrent = 3
    private let host: EngineHost
    private let launch: @Sendable (Routine) async throws -> TaskID
    private let resume: @Sendable (TaskID, String) async -> Void
    private var lastTick: Date?
    private var ticking = false

    init(host: EngineHost, launch: @escaping @Sendable (Routine) async throws -> TaskID, resume: @escaping @Sendable (TaskID, String) async -> Void) {
        self.host = host; self.launch = launch; self.resume = resume
    }

    /// Leftovers of a process that quit mid-claim: runs that never got a task, and waits whose task ended.
    func recover() async {
        do { try await host.routines?.reconcile() } catch { RickLog.error("Could not reconcile routine runs: \(error.localizedDescription)") }
        do { try await host.waits?.reconcile(now: host.now()) } catch { RickLog.error("Could not reconcile waits: \(error.localizedDescription)") }
    }

    func run() async {
        await recover()
        while !Task.isCancelled {
            await tick()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func tick() async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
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
        guard try await store.runningCount() < Self.maxConcurrent else { return }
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
        if now >= wait.deadlineAt {
            outcome = (.timedOut, "It did not happen within \(max(Int(wait.deadlineAt.timeIntervalSince(wait.createdAt) / 3600), 1)) hours.")
        } else if let spec = try? JSONDecoder().decode(WaitSpec.self, from: Data(wait.spec.utf8)) {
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
