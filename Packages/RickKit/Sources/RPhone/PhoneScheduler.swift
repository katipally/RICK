import Foundation
import RChat
import RStore
import RToolsCore

/// What the phone's `schedule` tool reaches: reminders and routines are rows in the one routines store, which syncs to the Mac. The phone only stores them; the Mac's scheduler is the one
/// that settles, fires and reconciles them (a phone-made routine arrives with a provisional `nextAt`), so none of those calls is made here. Follow-ups continue a Mac task and do not exist on the phone.
public struct PhoneScheduler: RoutineBackedScheduling {
    public let routines: RoutineStore
    public let now: @Sendable () -> Date
    public let zone: @Sendable () -> TimeZone
    /// Routine files live on the Mac. Here they are read from the synced rows and changed only by proposals the Mac applies.
    public let files: (any RoutineFileEditing)?
    public var savesRoutineFiles: Bool { false }

    public init(routines: RoutineStore, files: (any RoutineFileEditing)? = nil, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.routines = routines; self.files = files; self.now = now; self.zone = zone
    }

    public func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { try resolve(request).entry }

    private func resolve(_ request: ScheduleRequest) throws -> (entry: ScheduleEntry, repeating: RoutineSchedule?) {
        try resolve(request, taskID: nil) { _ in throw ChatError.invalidRequest("A follow-up continues a task on the Mac. Set a reminder here, or hand the work to the Mac.") }
    }

    public func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        let (planned, repeating) = try resolve(request)
        return try await commit(request, planned: planned, repeating: repeating, chat: nil, taskID: nil)
    }
}
