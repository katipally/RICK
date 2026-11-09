import Foundation

/// A stretch of time in one app, or for a browser on one site, which is what the scrubber's lane shows with an icon at its start.
public struct TimelineSpan: Sendable, Equatable {
    public let start: Date
    public let end: Date
    public let bundleID: String
    public let appName: String
    /// The site a browser span was on, nil for any other app and for a page without a public address.
    public let host: String?
    /// The first window title of the span, which a site icon's privacy check reads.
    public let windowTitle: String
}

/// The segments of a day folded into spans: neighbours in the same app (and site) become one, and a gap ends it.
public struct TimelineSpans: Sendable, Equatable {
    /// Segments of one app and site closer than this, in seconds, are one span: capture is idle between them.
    static let joinWithin: TimeInterval = 120

    public let spans: [TimelineSpan]
    /// Every app in `spans`, once.
    public let apps: [String]
    /// Running maximum of span ends, so the first span that reaches into a view is found by bisection.
    private let endFloor: [TimeInterval]

    /// `segments` oldest first, as `TimelineStore.segments(in:)` returns them. O(S).
    public init(segments: [TimelineSegmentRow]) {
        var spans: [TimelineSpan] = []
        var open = false
        for segment in segments {
            guard !segment.isGap else { open = false; continue }
            let host = FaviconPolicy.siteHost(bundleID: segment.bundleID, url: segment.url)
            if open, let last = spans.last, last.bundleID == segment.bundleID, last.host == host, segment.start.timeIntervalSince(last.end) <= Self.joinWithin {
                spans[spans.count - 1] = TimelineSpan(start: last.start, end: max(last.end, segment.end), bundleID: last.bundleID, appName: last.appName, host: host, windowTitle: last.windowTitle)
            } else {
                spans.append(TimelineSpan(start: segment.start, end: segment.end, bundleID: segment.bundleID, appName: segment.appName, host: host, windowTitle: segment.windowTitle))
            }
            open = true
        }
        var floor = -Double.infinity
        self.spans = spans
        endFloor = spans.map { floor = max(floor, $0.end.timeIntervalSinceReferenceDate); return floor }
        var seen = Set<String>()
        apps = spans.compactMap { seen.insert($0.bundleID).inserted ? $0.bundleID : nil }
    }

    /// The spans reaching into `interval`: from the first whose running-maximum end gets there to the first that starts after it. O(log S + visible).
    public func visible(in interval: DateInterval) -> Range<Int> {
        var (low, high) = (0, endFloor.count)
        let from = interval.start.timeIntervalSinceReferenceDate
        while low < high {
            let middle = (low + high) / 2
            if endFloor[middle] < from { low = middle + 1 } else { high = middle }
        }
        var end = low
        while end < spans.count, spans[end].start < interval.end { end += 1 }
        return low..<end
    }
}
