import Foundation
import Testing
@testable import RTimeline

private let base = Date(timeIntervalSince1970: 1_800_000_000)

private func segment(_ id: Int64, _ app: String, from: TimeInterval, to: TimeInterval, url: String? = nil, title: String = "", gap: Bool = false) -> TimelineSegmentRow {
    TimelineSegmentRow(id: id, isGap: gap, gapReason: gap ? "paused" : nil, bundleID: gap ? "" : app, appName: gap ? "" : app, windowTitle: title, url: url, start: base + from, end: base + to)
}

@Test func neighboursInOneAppFoldIntoOneSpan() {
    let spans = TimelineSpans(segments: [segment(1, "com.apple.dt.Xcode", from: 0, to: 30, title: "A"), segment(2, "com.apple.dt.Xcode", from: 40, to: 90, title: "B"), segment(3, "com.apple.Terminal", from: 100, to: 130)])
    #expect(spans.spans.map(\.bundleID) == ["com.apple.dt.Xcode", "com.apple.Terminal"])
    #expect(spans.spans[0].start == base && spans.spans[0].end == base + 90 && spans.spans[0].windowTitle == "A")
    #expect(spans.apps == ["com.apple.dt.Xcode", "com.apple.Terminal"])
}

@Test func aGapOrALongIdleEndsASpan() {
    let gap = TimelineSpans(segments: [segment(1, "com.apple.dt.Xcode", from: 0, to: 30), segment(2, "", from: 30, to: 60, gap: true), segment(3, "com.apple.dt.Xcode", from: 60, to: 90)])
    #expect(gap.spans.count == 2)
    let idle = TimelineSpans(segments: [segment(1, "com.apple.dt.Xcode", from: 0, to: 30), segment(2, "com.apple.dt.Xcode", from: 30 + TimelineSpans.joinWithin + 1, to: 400)])
    #expect(idle.spans.count == 2)
    #expect(idle.apps == ["com.apple.dt.Xcode"])
}

@Test func aBrowserSpanFollowsTheSiteAndOtherAppsIgnoreTheirAddress() {
    let spans = TimelineSpans(segments: [
        segment(1, "com.google.Chrome", from: 0, to: 20, url: "https://Docs.Example.com/d/1?tab=x"), segment(2, "com.google.Chrome", from: 20, to: 40, url: "https://docs.example.com/d/2"),
        segment(3, "com.google.Chrome", from: 40, to: 60, url: "https://news.example.org/"), segment(4, "com.google.Chrome", from: 60, to: 80, url: "http://localhost:3000/"),
        segment(5, "com.tinyspeck.slackmacgap", from: 80, to: 100, url: "https://app.slack.com/client"), segment(6, "com.tinyspeck.slackmacgap", from: 100, to: 120, url: "https://app.slack.com/other")
    ])
    #expect(spans.spans.map(\.host) == ["docs.example.com", "news.example.org", nil, nil])
    #expect(spans.spans.map(\.bundleID) == ["com.google.Chrome", "com.google.Chrome", "com.google.Chrome", "com.tinyspeck.slackmacgap"])
}

@Test func visibleSpansAreFoundByBisectionAndZeroSegmentsMakeNoSpans() {
    #expect(TimelineSpans(segments: []).spans.isEmpty)
    #expect(TimelineSpans(segments: []).visible(in: DateInterval(start: base, duration: 10)).isEmpty)
    let rows = (0..<1_000).map { index -> TimelineSegmentRow in
        let start = Double(index) * 10
        return segment(Int64(index), index % 2 == 0 ? "a.one" : "b.two", from: start, to: start + 9)
    }
    let spans = TimelineSpans(segments: rows)
    #expect(spans.spans.count == 1_000)
    let window = spans.visible(in: DateInterval(start: base + 5_000, end: base + 5_050))
    #expect(window == 500..<505)
    #expect(spans.visible(in: DateInterval(start: base + 99_999, duration: 5)).isEmpty)
}
