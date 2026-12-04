import Foundation
import RChat
import RStore
import RTools
import RToolsCore

/// What the `schedule` tool reaches, built for one turn. Reminders, timers, follow-ups and routines are all routines in one store, told apart by what they do:
/// a reminder surfaces a notice, a routine runs a prompt, and a follow-up is a prompt that continues the task that set it.
/// The scheduler in the app's engine is the only thing that fires them, so there is one owner of every timer.
public struct ScheduleService: RoutineBackedScheduling {
    /// A chat or task may hold this many follow-ups at once, each set at least this far ahead, so a wait never turns into a poll.
    static let followUpsPerTask = 3, followUpLead: TimeInterval = 600
    let waits: WaitStore
    public let routines: RoutineStore
    let tasks: TaskStore
    let taskID: TaskID?
    /// Where `runNow` starts a task. Nil when nobody is in the turn to approve what it needs, as in a task or a routine.
    let attended: (any TaskDelegating)?
    public let now: @Sendable () -> Date
    public let zone: @Sendable () -> TimeZone
    /// The folder of routine files, for the `read` and `write` actions. Nil where none is kept, as for the timers `system` sets.
    public let files: (any RoutineFileEditing)?

    public init(waits: WaitStore, routines: RoutineStore, tasks: TaskStore, taskID: TaskID?, attended: (any TaskDelegating)? = nil, files: (any RoutineFileEditing)? = nil, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.waits = waits; self.routines = routines; self.tasks = tasks; self.taskID = taskID; self.attended = attended; self.files = files; self.now = now; self.zone = zone
    }

    // MARK: planning

    public func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { try resolve(request).entry }

    private func resolve(_ request: ScheduleRequest) throws -> (entry: ScheduleEntry, repeating: RoutineSchedule?) {
        try resolve(request, taskID: taskID) { repeating in
            guard taskID != nil else { throw ChatError.invalidRequest("A follow-up needs a chat or task to continue.") }
            guard repeating == nil else { throw ChatError.invalidRequest("A follow-up happens once. Use run for a repeat.") }
            guard request.when >= now().addingTimeInterval(Self.followUpLead) else { throw ChatError.invalidRequest("Set a follow-up at least \(Int(Self.followUpLead / 60)) minutes ahead. Checking sooner is polling: use wait for something that finishes soon.") }
        }
    }

    // MARK: acting

    public func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        let (planned, repeating) = try resolve(request)
        if request.kind == .followUp, let taskID, try await routines.followUpTimes(of: taskID).count >= Self.followUpsPerTask {
            throw ChatError.invalidRequest("This chat already has \(Self.followUpsPerTask) follow-ups waiting. Cancel one with schedule cancel, or wait for one to fire.")
        }
        let chat = request.kind == .routine ? nil : try await taskID.asyncFlatMap { try await tasks.task($0)?.conversation }
        return try await commit(request, planned: planned, repeating: repeating, chat: chat, taskID: taskID)
    }

    public func cancel(_ id: String) async throws -> ScheduleEntry? {
        try await cancel(id, stopping: attended) { routine in
            // Nothing is left to wake the chat or task that parked on a follow-up, so it ends instead of waiting for good.
            if let task = routine.taskID, routine.isFollowUp { await waits.releaseIfIdle(task, tasks: tasks, reason: "The follow-up was cancelled.", now: now()) }
        }
    }

    public func runNow(_ id: String) async throws -> BackgroundSummary? {
        guard let attended else { throw ChatError.invalidRequest("Run now needs a chat with the user in it, so it is not available from a task or a routine. Tell the user to use Run now in the Routines tab.") }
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
