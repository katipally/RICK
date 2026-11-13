import Foundation
import RChat
import RStore
import RTools

/// What the `schedule` tool reaches, built for one turn: Rick's reminders, the waits that continue a chat or task, and routines.
/// The scheduler in the app's engine is the only thing that fires them, so there is one owner of every timer.
public struct ScheduleService: Scheduling {
    /// Next fire times shown for a request, and how far ahead a follow-up may be.
    static let shown = 3
    /// Runs of a routine the tool reports.
    static let recentRuns = 10
    static let horizon: TimeInterval = 366 * 86_400
    /// Starts the summary of every follow-up's wait, which is how the scheduler knows a time wait is one.
    public static let followUpSummary = "your follow-up: "
    let reminders: ReminderStore
    let waits: WaitStore
    let routines: RoutineStore
    let tasks: TaskStore
    let taskID: TaskID?
    /// Where `runNow` starts a task. Nil when nobody is in the turn to approve what it needs, as in a task or a routine.
    let attended: (any TaskDelegating)?
    let now: @Sendable () -> Date
    let zone: @Sendable () -> TimeZone

    public init(reminders: ReminderStore, waits: WaitStore, routines: RoutineStore, tasks: TaskStore, taskID: TaskID?, attended: (any TaskDelegating)? = nil, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.reminders = reminders; self.waits = waits; self.routines = routines; self.tasks = tasks; self.taskID = taskID; self.attended = attended; self.now = now; self.zone = zone
    }

    // MARK: planning

    public func plan(_ request: ScheduleRequest) throws -> ScheduleEntry {
        let zone = zone(), repeating = try request.repeats.map { try Self.recurrence($0, at: request.when, zone: zone) }
        guard request.when <= now().addingTimeInterval(Self.horizon) else { throw ChatError.invalidRequest("That is more than a year away.") }
        do {
            switch request.kind {
            case .remind: try ReminderStore.validate(ReminderDraft(title: request.title, dueAt: request.when, recurrence: repeating))
            case .followUp:
                guard taskID != nil else { throw ChatError.invalidRequest("A follow-up needs a chat or task to continue.") }
                guard repeating == nil else { throw ChatError.invalidRequest("A follow-up happens once. Use routine for a repeat.") }
            case .routine:
                try ScheduleTool.checkAllowed(request.allow)
                try RoutineStore.validate(RoutineDraft(name: request.title, prompt: request.note, schedule: repeating ?? .once(request.when)), now: now())
            }
        } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
        let first = request.kind == .routine ? (repeating ?? .once(request.when)).next(after: now(), in: zone) : request.when
        return ScheduleEntry(id: "", kind: request.kind, title: request.title, summary: repeating?.summary(in: zone) ?? "once", next: Self.fires(first, repeating, in: zone))
    }

    /// The model's words for a repeat as a schedule: `every 2 hours`, `daily`, `weekdays`, `weekends`, `weekly` (the day of `when`) or day names. Daily rules keep the clock time of `when`.
    static func recurrence(_ text: String, at when: Date, zone: TimeZone) throws -> RoutineSchedule {
        let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = ChatError.invalidRequest("repeats takes daily, weekdays, weekends, weekly, day names such as mon,wed,fri, or every 30m, 2h, 1d.")
        let units = ["m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60, "h": 3600, "hr": 3600, "hrs": 3600, "hour": 3600, "hours": 3600, "d": 86_400, "day": 86_400, "days": 86_400]
        do {
            if let match = words.wholeMatch(of: /every\s+(\d+)\s*([a-z]+)/), let count = Int(match.1), let unit = units[String(match.2)], count <= RoutineSchedule.maximumInterval / unit {
                let schedule = RoutineSchedule.every(seconds: count * unit)
                try schedule.validate()
                return schedule
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.hour, .minute, .weekday], from: when)
            let days = words == "weekly" ? ["sun", "mon", "tue", "wed", "thu", "fri", "sat"][(parts.weekday ?? 1) - 1] : words == "every day" ? "daily" : words
            return try RoutineSchedule.daily(at: String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0), days: days)
        } catch is RoutineError { throw invalid }
    }

    /// `first` and the times after it, at most `shown`. O(shown).
    public static func fires(_ first: Date?, _ schedule: RoutineSchedule?, in zone: TimeZone) -> [Date] {
        var times = first.map { [$0] } ?? []
        while times.count < shown, let last = times.last, let next = schedule?.next(after: last, in: zone) { times.append(next) }
        return times
    }

    // MARK: acting

    public func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        let planned = try plan(request), zone = zone(), repeating = try request.repeats.map { try Self.recurrence($0, at: request.when, zone: zone) }
        do {
            switch request.kind {
            case .remind:
                let chat = try? await taskID.asyncFlatMap { try await tasks.task($0)?.conversation }
                let added = try await reminders.add(ReminderDraft(title: request.title, dueAt: request.when, recurrence: repeating, why: request.note, chatID: chat, taskID: taskID), now: now())
                return ScheduleEntry(id: added.id, kind: .remind, title: added.title, summary: planned.summary, next: planned.next)
            case .followUp:
                guard let taskID else { throw ChatError.invalidRequest("A follow-up needs a chat or task to continue.") }
                let spec = WaitSpec(kind: .time, text: String(request.note.prefix(500)), until: request.when)
                let wait = try await waits.add(task: taskID, kind: spec.kind.rawValue, spec: String(decoding: try JSONEncoder().encode(spec), as: UTF8.self), summary: Self.followUpSummary + String(request.note.prefix(80)),
                                               deadline: request.when, checkEvery: max(Int(request.when.timeIntervalSince(now())), WaitProbe.localEvery), now: now())
                return ScheduleEntry(id: wait.id, kind: .followUp, title: String(request.note.prefix(80)), summary: "once", next: [request.when])
            case .routine:
                let added = try await routines.add(RoutineDraft(name: request.title, prompt: request.note, schedule: repeating ?? .once(request.when)), now: now(), system: zone)
                if !request.allow.isEmpty {
                    let grants = request.allow.map { name in
                        let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
                        return ApprovalGrant(tool: parts[0], action: parts[1], ceiling: .reversibleWrite, lifetime: .thisRoutine(added.id), createdAt: now(), source: "creation")
                    }
                    try await routines.grant(added.id, grants, now: now())
                }
                return ScheduleEntry(id: added.id, kind: .routine, title: added.name, summary: planned.summary, next: added.nextAt.map { Self.fires($0, added.schedule, in: zone) } ?? [])
            }
        } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
    }

    public func list() async throws -> [ScheduleEntry] {
        let zone = zone()
        let remind = try await reminders.live(limit: 50).map { Self.entry($0, in: zone) }
        let follow = try await waits.list().compactMap(Self.entry)
        let routine = try await routines.list().map { Self.entry($0, system: zone) }
        return (remind + follow + routine).sorted { ($0.next.first ?? .distantFuture, $0.id) < ($1.next.first ?? .distantFuture, $1.id) }
    }

    public func entry(_ id: String) async throws -> ScheduleEntry? {
        let zone = zone()
        if id.hasPrefix("rm_") { return try await reminders.reminder(id).flatMap { $0.isLive ? Self.entry($0, in: zone) : nil } }
        if id.hasPrefix("w_") { return try await waits.wait(id).flatMap(Self.entry) }
        if id.hasPrefix("r_") { return try await routines.routine(id).map { Self.entry($0, system: zone) } }
        return nil
    }

    private static func entry(_ reminder: Reminder, in zone: TimeZone) -> ScheduleEntry {
        ScheduleEntry(id: reminder.id, kind: .remind, title: reminder.title, summary: reminder.recurrence?.summary(in: zone) ?? "once", next: fires(reminder.dueAt, reminder.recurrence, in: zone))
    }

    /// Nil unless it is a pending follow-up, the only kind of wait `schedule` shows.
    private static func entry(_ wait: WaitRecord) -> ScheduleEntry? {
        guard wait.state == .pending, wait.kind == WaitSpec.Kind.time.rawValue else { return nil }
        let spec = try? JSONDecoder().decode(WaitSpec.self, from: Data(wait.spec.utf8))
        return ScheduleEntry(id: wait.id, kind: .followUp, title: spec?.text ?? wait.summary, summary: "once", next: [spec?.until ?? wait.deadlineAt])
    }

    private static func entry(_ routine: Routine, system: TimeZone) -> ScheduleEntry {
        let zone = routine.timeZone(system: system)
        return ScheduleEntry(id: routine.id, kind: .routine, title: routine.name, summary: (routine.enabled ? "" : "off, ") + routine.schedule.summary(in: zone),
                             next: routine.enabled ? routine.nextAt.map { fires($0, routine.schedule, in: zone) } ?? [] : [])
    }

    public func cancel(_ id: String) async throws -> ScheduleEntry? {
        let zone = zone()
        if id.hasPrefix("rm_") {
            guard let gone = try await reminders.dismiss(id, now: now()) else { return nil }
            return ScheduleEntry(id: id, kind: .remind, title: gone.title, summary: "", next: [])
        }
        if id.hasPrefix("w_") {
            guard let wait = try await waits.wait(id), wait.kind == WaitSpec.Kind.time.rawValue, try await waits.end(id, .cancelled, result: "Cancelled.", now: now()) else { return nil }
            // Nothing is left to wake the chat or task that parked on it, so it ends instead of waiting for good.
            if try await waits.pending(of: wait.taskID).isEmpty {
                _ = try await tasks.update(wait.taskID) { record in
                    guard record.status == .waiting else { return [] }
                    record.status = .completed; record.outcome = .completed; record.progress = "The follow-up was cancelled."; record.updatedAt = now()
                    return [.turnEnded(status: .completed, outcome: .completed), .taskStatus(status: .completed, reason: "follow-up cancelled")]
                }
            }
            return ScheduleEntry(id: id, kind: .followUp, title: (try? JSONDecoder().decode(WaitSpec.self, from: Data(wait.spec.utf8)))?.text ?? wait.summary, summary: "", next: [])
        }
        if id.hasPrefix("r_") {
            guard let routine = try await routines.routine(id) else { return nil }
            try await routines.remove(id)
            return ScheduleEntry(id: id, kind: .routine, title: routine.name, summary: routine.schedule.summary(in: zone), next: [])
        }
        return nil
    }

    public func runs(of id: String) async throws -> [ScheduleRun]? {
        guard id.hasPrefix("r_"), try await routines.routine(id) != nil else { return nil }
        return try await routines.runs(of: id, limit: Self.recentRuns).map { ScheduleRun(at: $0.startedAt, result: Self.result($0), taskID: $0.taskID) }
    }

    static func result(_ run: RoutineRun) -> String {
        switch run.kind {
        case .quiet: run.note.isEmpty || run.note == RoutineRun.nothingChanged ? "quiet, no change" : "quiet, no change: \(run.note)"
        case .skipped: run.note.isEmpty ? "skipped" : run.note
        case .ran: run.taskBlocked ?? ((run.taskStatus?.rawValue ?? "ran") + (run.taskOutcome.map { $0 == .completed ? "" : " (\($0.rawValue))" } ?? ""))
        }
    }

    public func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry? {
        guard id.hasPrefix("r_"), try await routines.routine(id) != nil else { return nil }
        do { try await routines.setEnabled(id, enabled, now: now(), system: zone()) } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
        guard let routine = try await routines.routine(id) else { return nil }
        let zone = routine.timeZone(system: zone())
        return ScheduleEntry(id: id, kind: .routine, title: routine.name, summary: routine.schedule.summary(in: zone), next: routine.nextAt.map { Self.fires($0, routine.schedule, in: zone) } ?? [])
    }

    public func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? {
        guard id.hasPrefix("r_"), let routine = try await routines.routine(id) else { return nil }
        let system = zone(), routineZone = routine.timeZone(system: system)
        do {
            let draft = RoutineDraft(name: change.title ?? routine.name, prompt: change.note ?? routine.prompt, schedule: try Self.schedule(after: change, was: routine.schedule, in: routineZone), zone: routine.zone, missed: routine.missed, check: routine.check)
            return Self.entry(try await routines.update(id, draft, now: now(), system: system), system: system)
        } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
    }

    /// A routine's schedule after an edit: `repeats` with `when` replaces it as `add` reads them, and a lone `when` moves a once routine or the clock time of a daily one.
    static func schedule(after change: ScheduleEdit, was old: RoutineSchedule, in zone: TimeZone) throws -> RoutineSchedule {
        guard let when = change.when else {
            if change.repeats != nil { throw ChatError.invalidRequest("Give when with repeats, the first time it runs.") }
            return old
        }
        if let repeats = change.repeats { return try recurrence(repeats, at: when, zone: zone) }
        switch old {
        case .once: return .once(when)
        case .daily(_, _, let weekdays):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.hour, .minute], from: when)
            return .daily(hour: parts.hour ?? 0, minute: parts.minute ?? 0, weekdays: weekdays)
        case .every: throw ChatError.invalidRequest("Give repeats with when to change how often it runs.")
        }
    }

    public func runNow(_ id: String) async throws -> BackgroundSummary? {
        guard let attended else { throw ChatError.invalidRequest("Run now needs a chat with the user in it, so it is not available from a task or a routine. Tell the user to use Run now with me in the Routines tab.") }
        guard id.hasPrefix("r_"), let routine = try await routines.routine(id) else { return nil }
        return try await attended.start(routine: routine.id, brief: routine.prompt, from: taskID)
    }

    /// Cancels by id for an undo and says what it was, nil when it was already gone.
    public func undo(_ id: String) async throws -> String? { try await cancel(id)?.title }
}

private extension Optional {
    func asyncFlatMap<T>(_ transform: (Wrapped) async throws -> T?) async rethrows -> T? {
        guard let self else { return nil }
        return try await transform(self)
    }
}

extension ScheduleService {
    /// The `schedule` tool for one turn. `taskID` is the chat or task a follow-up continues; without one the tool still sets reminders and routines.
    public func tool(approver: Approver, trace: ToolTrace, system: ToolSystem, userWords: String, readOnly: Bool, caller: String) -> ScheduleTool {
        ScheduleTool(service: self, approver: approver, trace: trace, calendar: system.calendar, now: system.now, userWords: userWords, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller)
    }
}
