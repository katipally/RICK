import Foundation
import RStore
import RToolsCore

/// What the phone's `schedule` and `watch` tools reach: reminders and watches are rows in the agenda, which syncs to the Mac. The Mac runs watches and fires reminders; the phone also
/// shows its reminders as local notifications. Follow-ups continue a Mac task and do not exist on the phone.
public struct PhoneScheduler: AgendaScheduling {
    public let agenda: AgendaStore
    public let now: @Sendable () -> Date
    public let zone: @Sendable () -> TimeZone
    public var keepsFollowUps: Bool { false }

    public init(agenda: AgendaStore, now: @escaping @Sendable () -> Date = { Date() }, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
        self.agenda = agenda; self.now = now; self.zone = zone
    }

    public func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { try resolve(request, taskID: nil).entry }

    public func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        let (planned, cadence) = try resolve(request, taskID: nil)
        return try await commit(request, planned: planned, cadence: cadence, chat: nil, taskID: nil)
    }
}
