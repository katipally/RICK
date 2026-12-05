import Foundation
import RChat
import RStore
import RTools
import RToolsCore

/// What the `schedule` tool reaches on the Mac, built for one turn: reminders, timers and follow-ups in the agenda.
/// The scheduler in the app's engine is the only thing that fires them, so there is one owner of every timer.
public struct ScheduleService: AgendaScheduling {
    /// A chat or task may hold this many follow-ups at once, each set at least this far ahead, so a wait never turns into a poll.
    static let followUpsPerTask = 3, followUpLead: TimeInterval = 600
    let waits: WaitStore
    public let agenda: AgendaStore
    let tasks: TaskStore
    let taskID: TaskID?
    public let now: @Sendable () -> Date
    public let zone: @Sendable () -> TimeZone
    public var keepsFollowUps: Bool { true }

    public init(waits: WaitStore, agenda: AgendaStore, tasks: TaskStore, taskID: TaskID?, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.waits = waits; self.agenda = agenda; self.tasks = tasks; self.taskID = taskID; self.now = now; self.zone = zone
    }

    public func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { try checked(request).entry }

    private func checked(_ request: ScheduleRequest) throws -> (entry: ScheduleEntry, cadence: Cadence) {
        if request.kind == .followUp {
            guard taskID != nil else { throw ChatError.invalidRequest("A follow-up needs a chat or task to continue.") }
            guard request.repeats == nil else { throw ChatError.invalidRequest("A follow-up happens once. Use watch for something to check again and again.") }
            guard request.when >= now().addingTimeInterval(Self.followUpLead) else { throw ChatError.invalidRequest("Set a follow-up at least \(Int(Self.followUpLead / 60)) minutes ahead. Checking sooner is polling: use wait for something that finishes soon.") }
        }
        return try resolve(request, taskID: taskID)
    }

    public func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        let (planned, cadence) = try checked(request)
        if request.kind == .followUp, let taskID, try await agenda.followUps(of: taskID).count >= Self.followUpsPerTask {
            throw ChatError.invalidRequest("This chat already has \(Self.followUpsPerTask) follow-ups waiting. Cancel one with schedule cancel, or wait for one to fire.")
        }
        let chat = if let taskID { try await tasks.task(taskID)?.conversation } else { String?.none }
        return try await commit(request, planned: planned, cadence: cadence, chat: chat, taskID: taskID)
    }

    /// Dismisses a reminder or follow-up. Nothing is left to wake the chat or task that parked on a follow-up, so it ends instead of waiting for good.
    public func cancel(_ id: String) async throws -> ScheduleEntry? {
        guard let item = try await live(id), try await agenda.setStatus(id, .dismissed, now: now()) != nil else { return nil }
        if item.kind == .followUp, let task = item.taskID { await waits.releaseIfIdle(task, tasks: tasks, reason: "The follow-up was cancelled.", now: now()) }
        var gone = Self.entry(item, system: zone())
        gone.next = []
        return gone
    }

    /// Cancels by id for an undo and says what it was, nil when it was already gone.
    public func undo(_ id: String) async throws -> String? { try await cancel(id)?.title }
}

extension ScheduleService {
    /// The `schedule` tool for one turn. `taskID` is the chat or task a follow-up continues; without one the tool still sets reminders.
    public func tool(approver: Approver, trace: ToolTrace, system: ToolSystem, userWords: String, readOnly: Bool, caller: String) -> ScheduleTool {
        ScheduleTool(service: self, approver: approver, trace: trace, calendar: system.calendar, now: system.now, userWords: userWords, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller)
    }
}
