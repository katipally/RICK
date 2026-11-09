import Foundation
import Observation
import RHome
import RTimeline

enum TimeTravelSection: String, CaseIterable, Identifiable {
    case timeline, search, meetings, memory
    var id: String { rawValue }

    var label: String {
        switch self {
        case .timeline: String(localized: "Timeline")
        case .search: String(localized: "Search")
        case .meetings: String(localized: "Meetings")
        case .memory: String(localized: "Memory")
        }
    }
}

/// What the Time Travel tab remembers while the notch is open: the subtab, the day on the timeline, the search, and what the capture is doing.
/// The notch owns it, so closing the panel or visiting another tab keeps the place.
@MainActor @Observable
final class TimeTravelUIState {
    var section = TimeTravelSection.timeline
    var status = TimelineStatus.off
    private(set) var timeline: TimelineModel?
    private(set) var search: TimelineSearchModel?
    @ObservationIgnored private var attached: ObjectIdentifier?

    /// Builds the models for `store` once. `meetingRanges` answers which stretches of an interval were recorded meetings, drawn as a strip on the scrubber;
    /// `siteIcons` says, each time one is wanted, whether and for whom site icons may be fetched.
    func attach(_ store: TimelineStore?, meetingRanges: @escaping (DateInterval) async -> [DateInterval], siteIcons: @escaping @MainActor () -> FaviconPolicy) {
        guard let store else { timeline = nil; search = nil; attached = nil; return }
        guard attached != ObjectIdentifier(store) else { return }
        attached = ObjectIdentifier(store)
        let icons = TimelineIcons(favicons: store.favicons, policy: siteIcons)
        timeline = TimelineModel(store: store, icons: icons, meetingRanges: meetingRanges)
        search = TimelineSearchModel(store: store, icons: icons)
    }

    /// Opens the Timeline on a frame by its id and the time it was captured. Nothing happens without a frame.
    func open(frame id: Int64?, at time: Date) {
        guard let id else { return }
        section = .timeline
        timeline?.show(frame: id, at: time)
    }

    /// Opens the Timeline on a search hit's frame.
    func open(_ hit: TimelineHit) {
        section = .timeline
        timeline?.show(frame: hit.frameID, at: hit.time)
    }
}
