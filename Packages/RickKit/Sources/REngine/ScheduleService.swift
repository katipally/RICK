import Foundation
import RChat
import RStore
import RTools

/// What the `schedule` tool reaches, built for one turn. Reminders, timers, follow-ups and routines are all routines in one store, told apart by what they do:
/// a reminder surfaces a notice, a routine runs a prompt, and a follow-up is a prompt that continues the task that set it.
/// The scheduler in the app's engine is the only thing that fires them, so there is one owner of every timer.
public struct ScheduleService: Scheduling {
    /// Next fire times shown for a request, and how far ahead anything may be set.
    static let shown = 3
    /// Runs of a routine the tool reports.
    static let recentRuns = 10
    /// Items `list` reads, soonest first. The tool shows fewer.
    static let listed = 200
    static let horizon: TimeInterval = 366 * 86_400
    /// A chat or task may hold this many follow-ups at once, each set at least this far ahead, so a wait never turns into a poll.
    static let followUpsPerTask = 3, followUpLead: TimeInterval = 600
    let waits: WaitStore
    let routines: RoutineStore
    let tasks: TaskStore
    let taskID: TaskID?
    /// Where `runNow` starts a task. Nil when nobody is in the turn to approve what it needs, as in a task or a routine.
    let attended: (any TaskDelegating)?
    let now: @Sendable () -> Date
    let zone: @Sendable () -> TimeZone

    public init(waits: WaitStore, routines: RoutineStore, tasks: TaskStore, taskID: TaskID?, attended: (any TaskDelegating)? = nil, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.waits = waits; self.routines = routines; self.tasks = tasks; self.taskID = taskID; self.attended = attended; self.now = now; self.zone = zone
    }

    // MARK: planning

    public func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { try resolve(request).entry }

    /// What a request means: the entry it would make and the schedule its repeat words read as, checked, so `add` stores what `plan` showed.
    private func resolve(_ request: ScheduleRequest) throws -> (entry: ScheduleEntry, repeating: RoutineSchedule?) {
        let zone = zone(), repeating = try request.repeats.map { try Self.recurrence($0, at: request.when, zone: zone) }
        guard request.when <= now().addingTimeInterval(Self.horizon) else { throw ChatError.invalidRequest("That is more than a year away.") }
        do {
            switch request.kind {
            case .remind: break
            case .followUp:
                guard taskID != nil else { throw ChatError.invalidRequest("A follow-up needs a chat or task to continue.") }
                guard repeating == nil else { throw ChatError.invalidRequest("A follow-up happens once. Use run for a repeat.") }
                guard request.when >= now().addingTimeInterval(Self.followUpLead) else { throw ChatError.invalidRequest("Set a follow-up at least \(Int(Self.followUpLead / 60)) minutes ahead. Checking sooner is polling: use wait for something that finishes soon.") }
            case .routine: try ScheduleTool.checkAllowed(request.allow)
            }
            try RoutineStore.validate(try draft(request, repeating: repeating, chat: nil), now: now())
        } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
        let first = request.kind == .remind ? request.when : (repeating ?? .once(request.when)).next(after: now(), in: zone)
        return (ScheduleEntry(id: "", kind: request.kind, title: Self.title(request), summary: (repeating?.summary(in: zone) ?? "once") + (try Self.check(request.check).map { ", only " + $0.summary } ?? ""), next: Self.fires(first, repeating, in: zone), isTimer: request.timer, repeats: repeating.map(Self.pattern) ?? .once), repeating)
    }

    private static func title(_ request: ScheduleRequest) -> String { request.kind == .followUp ? request.note.clipped(characters: RoutineStore.maxName) : request.title }

    private func draft(_ request: ScheduleRequest, repeating: RoutineSchedule?, chat: String?) throws -> RoutineDraft {
        let schedule = repeating ?? .once(request.when)
        switch request.kind {
        case .remind: return RoutineDraft(name: request.title, prompt: request.note, schedule: schedule, action: .remind, timer: request.timer, chatID: chat, taskID: taskID)
        case .followUp: return RoutineDraft(name: Self.title(request), prompt: String(request.note.prefix(RoutineStore.maxWhy)), schedule: schedule, chatID: chat, taskID: taskID)
        case .routine: return RoutineDraft(name: request.title, prompt: request.note, schedule: schedule, check: try Self.check(request.check))
        }
    }

    /// The routine check a tool request names. A file needs its absolute path and the calendar looks ahead a day; mail and messages take words or none.
    static func check(_ check: ScheduleCheck?) throws -> RoutineCheck? {
        guard let check else { return nil }
        switch check.watch {
        case .mail: return .mailChanged(query: check.query)
        case .messages: return .messagesChanged(query: check.query)
        case .calendar: return .calendarChanged(hours: RoutineCheck.defaultLookAhead)
        case .file:
            guard let path = check.query, path.hasPrefix("/") else { throw ChatError.invalidRequest("watch file needs query, the file's absolute path.") }
            return .fileChanged(path: path)
        }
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
        let (planned, repeating) = try resolve(request), zone = zone()
        if request.kind == .followUp, let taskID, try await routines.followUpTimes(of: taskID).count >= Self.followUpsPerTask {
            throw ChatError.invalidRequest("This chat already has \(Self.followUpsPerTask) follow-ups waiting. Cancel one with schedule cancel, or wait for one to fire.")
        }
        do {
            let chat = request.kind == .routine ? nil : try await taskID.asyncFlatMap { try await tasks.task($0)?.conversation }
            let added = try await routines.add(try draft(request, repeating: repeating, chat: chat), now: now(), system: zone)
            if request.kind == .routine, !request.allow.isEmpty {
                let grants = request.allow.map { name in
                    let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
                    return ApprovalGrant(tool: parts[0], action: parts[1], ceiling: .reversibleWrite, lifetime: .thisRoutine(added.id), createdAt: now(), source: "creation")
                }
                try await routines.grant(added.id, grants, now: now())
            }
            return ScheduleEntry(id: added.id, kind: request.kind, title: added.name, summary: planned.summary, next: planned.next, isTimer: added.timer, repeats: planned.repeats)
        } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
    }

    public func list() async throws -> [ScheduleEntry] {
        let zone = zone()
        return try await routines.soonest(limit: Self.listed).map { Self.entry($0, system: zone) }
    }

    public func entry(_ id: String) async throws -> ScheduleEntry? {
        try await routines.routine(id).flatMap { $0.isLive ? Self.entry($0, system: zone()) : nil }
    }

    private static func kind(_ routine: Routine) -> ScheduleRequest.Kind { routine.action == .remind ? .remind : routine.isFollowUp ? .followUp : .routine }

    /// A reminder surfaced and not yet finished says it is due, whether or not it repeats.
    private static func entry(_ routine: Routine, system: TimeZone) -> ScheduleEntry {
        let zone = routine.timeZone(system: system)
        let summary = (routine.enabled ? "" : "off, ") + (routine.notifiedAt != nil ? "due, " : "") + (routine.repeats ? routine.schedule.summary(in: zone) : "once") + (routine.check.map { ", only " + $0.summary } ?? "")
        return ScheduleEntry(id: routine.id, kind: kind(routine), title: routine.name, summary: summary, next: routine.enabled ? routine.nextAt.map { fires($0, routine.schedule, in: zone) } ?? [] : [], isTimer: routine.timer,
                             repeats: pattern(routine.schedule), enabled: routine.enabled)
    }

    static func pattern(_ schedule: RoutineSchedule) -> ScheduleRepeat {
        switch schedule {
        case .once: .once
        case .every: .interval
        case .daily(_, _, let weekdays): weekdays.isEmpty ? .daily : Set(weekdays) == [2, 3, 4, 5, 6] ? .weekdays : .weekly
        }
    }

    public func cancel(_ id: String) async throws -> ScheduleEntry? {
        let zone = zone()
        guard let routine = try await routines.routine(id), routine.isLive else { return nil }
        let gone = ScheduleEntry(id: id, kind: Self.kind(routine), title: routine.name, summary: "", next: [], isTimer: routine.timer)
        if routine.action == .prompt, !routine.isFollowUp {
            try await routines.remove(id, stopping: attended)
            return ScheduleEntry(id: id, kind: .routine, title: routine.name, summary: routine.schedule.summary(in: zone), next: [])
        }
        guard try await routines.dismiss(id, now: now()) != nil else { return nil }
        // Nothing is left to wake the chat or task that parked on a follow-up, so it ends instead of waiting for good.
        if let task = routine.taskID, routine.isFollowUp { await waits.releaseIfIdle(task, tasks: tasks, reason: "The follow-up was cancelled.", now: now()) }
        return gone
    }

    public func runs(of id: String) async throws -> [ScheduleRun]? {
        guard try await routines.routine(id) != nil else { return nil }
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
        guard try await routines.routine(id) != nil else { return nil }
        do { try await routines.setEnabled(id, enabled, now: now(), system: zone()) } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
        return try await routines.routine(id).map { Self.entry($0, system: zone()) }
    }

    public func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? {
        guard let routine = try await routines.routine(id), routine.isLive else { return nil }
        let system = zone(), routineZone = routine.timeZone(system: system)
        var change = change
        if change.repeats != nil { change.when = change.when ?? routine.nextAt }
        do {
            let draft = RoutineDraft(name: change.title ?? routine.name, prompt: change.note ?? routine.prompt, schedule: try Self.schedule(after: change, was: routine.schedule, in: routineZone), zone: routine.zone, missed: routine.missed, check: routine.check,
                                     action: routine.action, timer: routine.timer, chatID: routine.chatID, meetingID: routine.meetingID, taskID: routine.taskID)
            return Self.entry(try await routines.update(id, draft, now: now(), system: system), system: system)
        } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
    }

    /// A routine's schedule after an edit: `repeats` with `when` replaces it as `add` reads them, and a lone `when` moves a once routine or the clock time of a daily one.
    static func schedule(after change: ScheduleEdit, was old: RoutineSchedule, in zone: TimeZone) throws -> RoutineSchedule {
        guard let when = change.when else {
            if change.repeats != nil { throw ChatError.invalidRequest("Give when with repeats, the first time it runs.") }
            return old
        }
        if let repeats = change.repeats { return repeats == "once" ? .once(when) : try recurrence(repeats, at: when, zone: zone) }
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
        guard try await routines.routine(id) != nil else { return nil }
        do { return try await routines.startNow(id, via: attended, from: taskID, now: now()) } catch let error as RoutineError { throw ChatError.invalidRequest(error.message) }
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
