import CryptoKit
import Foundation
import RHome
import RToolsCore

/// What a routine's code check reads from the system. Nothing here asks the person or calls a model.
public struct RoutineProbe: Sendable {
    public enum Reading: Equatable, Sendable {
        case state(String)
        /// The source cannot be read now, with the reason. The routine stays quiet and keeps its last state.
        case unavailable(String)
    }

    let events: any EventStoring
    let grant: @Sendable (Access) -> Grant
    /// Rick's own Mail and Messages index, once the app has opened it. Nil until then, which reads as unavailable.
    let personal: @Sendable () async -> (any PersonalSearching)?

    public init(events: any EventStoring, grant: @escaping @Sendable (Access) -> Grant, personal: @escaping @Sendable () async -> (any PersonalSearching)? = { nil }) {
        self.events = events; self.grant = grant; self.personal = personal
    }
    public init(events: any EventStoring = EventKitStore.shared, personal: @escaping @Sendable () async -> (any PersonalSearching)? = { nil }) { self.init(events: events, grant: LiveGrants.status, personal: personal) }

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

    /// What changed in Rick's index of `origin`, for `query` when given. It reads the index only, so a source that is off or not yet open reports `unavailable` and nothing is prompted.
    public func personal(_ origin: PersonalOrigin, query: String?) async -> Reading {
        guard let index = await personal() else { return .unavailable("Rick's mail and messages index is not open, so nothing was checked.") }
        switch await index.changeToken(origin: origin, query: query) {
        case .token(let token): return .state(token)
        case .unavailable(let why): return .unavailable(why)
        }
    }
}
