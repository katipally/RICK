import CryptoKit
import Foundation

/// What a routine's code check reads from the system. Nothing here asks the person or calls a model.
public struct RoutineProbe: Sendable {
    public enum Reading: Equatable, Sendable {
        case state(String)
        /// The source cannot be read now, with the reason. The routine stays quiet and keeps its last state.
        case unavailable(String)
    }

    let events: any EventStoring
    let grant: @Sendable (Access) -> Grant

    public init(events: any EventStoring, grant: @escaping @Sendable (Access) -> Grant) { self.events = events; self.grant = grant }
    public init(events: any EventStoring = LiveEventStore.shared) { self.init(events: events, grant: LiveGrants.status) }

    /// A hash of the id, start and title of every event still to end that starts within `hours` of `now`. O(n log n) in the events found.
    /// It reads only what the calendar card is already allowed to: without a grant it reports `unavailable` and never raises the system prompt.
    public func calendar(hours: Int, now: Date) async -> Reading {
        guard grant(.calendar) == .granted else { return .unavailable("Calendar access is off for Rick, so nothing was checked.") }
        let end = now.addingTimeInterval(TimeInterval(hours) * 3600)
        do {
            let lines = try await events.events(from: now, to: end).filter { $0.end > now }.map { "\($0.id)\t\($0.start.timeIntervalSince1970)\t\($0.title)" }.sorted()
            return .state(SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined())
        } catch { return .unavailable("The calendar could not be read: \(error.localizedDescription)") }
    }
}
