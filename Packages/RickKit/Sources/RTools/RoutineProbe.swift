import CryptoKit
import Foundation
import RHome
import RToolsCore

/// What a routine's code check reads from the system. Nothing here asks the person or calls a model.
public struct RoutineProbe: Sendable {
    public enum Reading: Equatable, Sendable {
        case state(String)
        /// A state that carries what it found, for a check that starts a run with it: the event about to start.
        case found(state: String, detail: String)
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

    /// The first event that starts within `minutes` of `now` and has every word of `query` in its title or location, as `found`, or the state `leadNone` when there is none. The state is the event's id and start,
    /// so a run fires once per event however often this is read. Reads only what the calendar card may. O(n) in the events of the window.
    public func calendarLead(minutes: Int, query: String?, now: Date) async -> Reading {
        guard grant(.calendar) == .granted else { return .unavailable("Calendar access is off for Rick, so nothing was checked.") }
        let words = (query ?? "").lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        do {
            let found = try await events.events(from: now, to: now.addingTimeInterval(TimeInterval(minutes) * 60)).filter { event in
                !event.allDay && event.start > now && (event.busy ?? true) && { let text = (event.title + " " + event.location).lowercased(); return words.allSatisfy(text.contains) }()
            }.min { $0.start < $1.start }
            guard let event = found else { return .state(Self.leadNone) }
            let place = event.location.isEmpty ? "" : " at " + event.location
            let detail = "\(event.title)\(place), starts " + event.start.formatted(date: .omitted, time: .shortened) + (event.attendees.map { $0.isEmpty ? "" : ", with " + $0.prefix(5).joined(separator: ", ") } ?? "")
            return .found(state: "\(event.id)@\(Int(event.start.timeIntervalSince1970))", detail: String(detail.prefix(RoutineProbe.maxContext)))
        } catch { return .unavailable("The calendar could not be read: \(error.localizedDescription)") }
    }

    public static let leadNone = "none"
    /// Characters of an event or item passed into a run as context.
    public static let maxContext = 2_000

    /// The mail or messages that arrived after the index state `before`, newest first, as lines capped to `maxContext`. Nil when none can be read. The text is from outside, so a run is told it is data.
    public func newItems(_ origin: PersonalOrigin, query: String?, since before: String?) async -> String? {
        await personal()?.newItems(origin: origin, query: query, since: before, characters: Self.maxContext)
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
