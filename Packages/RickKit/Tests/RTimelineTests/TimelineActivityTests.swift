import Foundation
import GRDB
import RHome
import Testing
@testable import RTimeline

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

private struct Rig {
    let store: TimelineStore

    init(embedder: MemoryEmbedder? = nil) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = TimelineStore(database: try .inMemory(), directory: directory, embedder: embedder)
    }

    /// A closed segment of `app` from `start` for `seconds`, with a frame at its start and at its end.
    @discardableResult
    func span(_ app: String, title: String = "", url: String? = nil, from start: TimeInterval, for seconds: TimeInterval, text: String = "synthetic words") async throws -> Int64 {
        let id = try await store.openSegment(NewSegment(bundleID: "com.test.\(app.lowercased())", appName: app, windowTitle: title, url: url, displayID: 1, start: noon + start))
        for offset in [0, seconds] {
            let time = noon + start + offset
            _ = try await store.insertFrame(NewFrame(time: time, segmentID: id, trigger: "test", text: offset == 0 ? text : nil, textSource: .ax, width: 10, height: 10, still: "\(Int(time.timeIntervalSince1970 * 1000)).heic"))
        }
        try await store.closeSegment(id, end: noon + start + seconds, digest: text)
        return id
    }
}

private func range(_ from: TimeInterval, _ to: TimeInterval) -> (Date, Date) { (noon + from, noon + to) }

@Test func activityTotalsTimePerAppAndRanksWindowsAndSites() async throws {
    let rig = try Rig()
    try await rig.span("Safari", title: "Docs", url: "https://example.com/a?token=secret", from: 0, for: 600)
    try await rig.span("Safari", title: "Docs", url: "https://example.com/b", from: 600, for: 300)
    try await rig.span("Safari", title: "Inbox", url: "https://mail.example.org/x", from: 900, for: 60)
    try await rig.span("Xcode", title: "Project", from: 960, for: 1_200)
    let (from, to) = range(0, 3_600)
    let activity = try await rig.store.activity(from: from, to: to, app: nil)
    #expect(activity.apps.map(\.app) == ["Xcode", "Safari"])
    #expect(activity.apps[0].seconds == 1_200 && activity.apps[0].titles == [.init(name: "Project", seconds: 1_200)] && activity.apps[0].hosts.isEmpty)
    let safari = activity.apps[1]
    #expect(safari.seconds == 960 && safari.bundleID == "com.test.safari")
    #expect(safari.titles == [.init(name: "Docs", seconds: 900), .init(name: "Inbox", seconds: 60)])
    #expect(safari.hosts == [.init(name: "example.com", seconds: 900), .init(name: "mail.example.org", seconds: 60)])
    #expect(activity.seconds == 2_160)
    #expect(!safari.hosts.contains { $0.name.contains("token") }, "a site is its host, never the query")
}

@Test func activityCountsOnlyTheSegmentsAVisibilityRuleAccepts() async throws {
    let rig = try Rig()
    try await rig.span("Safari", title: "Docs", url: "https://example.com/a", from: 0, for: 600)
    try await rig.span("Safari", title: "Private", url: "https://hidden.example/a", from: 600, for: 300)
    try await rig.span("Vault", title: "Keys", from: 900, for: 600)
    let (from, to) = range(0, 3_600)
    let activity = try await rig.store.activity(from: from, to: to, app: nil) { bundleID, _, title in bundleID != "com.test.vault" && title != "Private" }
    #expect(activity.apps.map(\.app) == ["Safari"] && activity.seconds == 600)
    #expect(activity.apps[0].titles == [.init(name: "Docs", seconds: 600)] && activity.apps[0].hosts == [.init(name: "example.com", seconds: 600)])
}

@Test func activityCountsASegmentOnlyForThePartInsideTheRangeAndIgnoresGapsAndOtherTimes() async throws {
    let rig = try Rig()
    try await rig.span("Safari", from: -600, for: 1_200)
    try await rig.span("Notes", from: 5_000, for: 100)
    _ = try await rig.store.openSegment(NewSegment(kind: .gap, gapReason: "locked", bundleID: "", appName: "", displayID: 1, start: noon + 700))
    let (from, to) = range(0, 3_600)
    let activity = try await rig.store.activity(from: from, to: to, app: nil)
    #expect(activity.apps.map(\.app) == ["Safari"] && activity.apps[0].seconds == 600)
    #expect(try await rig.store.activity(from: to, to: from, app: nil).apps.isEmpty)
    #expect(try await rig.store.activity(from: noon + 10_000, to: noon + 20_000, app: nil).seconds == 0)
}

@Test func activityFiltersByAppNameOrBundleIdAndIsBlankWhenNothingMatches() async throws {
    let rig = try Rig()
    try await rig.span("Safari", from: 0, for: 120)
    try await rig.span("Xcode", from: 120, for: 60)
    let (from, to) = range(0, 600)
    #expect(try await rig.store.activity(from: from, to: to, app: "safari").apps.map(\.app) == ["Safari"])
    #expect(try await rig.store.activity(from: from, to: to, app: "com.test.xcode").apps.map(\.app) == ["Xcode"])
    #expect(try await rig.store.activity(from: from, to: to, app: "Mail").apps.isEmpty)
    #expect(try await rig.store.activity(from: from, to: to, app: "  ").apps.count == 2)
}

@Test func activityKeepsOnlyTheTopWindowsPerAppAndStaysCheapOnManySegments() async throws {
    let rig = try Rig()
    for index in 0..<400 { try await rig.span("Safari", title: "Page \(index % 7)", url: "https://h\(index % 5).example.com/", from: Double(index) * 10, for: 10 + Double(index % 3)) }
    let (from, to) = range(0, 5_000)
    let started = ContinuousClock.now
    let activity = try await rig.store.activity(from: from, to: to, app: nil)
    #expect(ContinuousClock.now - started < .seconds(2))
    #expect(activity.apps.count == 1 && activity.apps[0].titles.count == TimelineStore.activityPlaces && activity.apps[0].hosts.count == TimelineStore.activityPlaces)
    #expect(activity.apps[0].titles.map(\.seconds) == activity.apps[0].titles.map(\.seconds).sorted(by: >))
}

@Test func theActivityRangeIsServedFromTheSegmentTimeIndex() async throws {
    let rig = try Rig()
    let plan = try await rig.store.database.writer.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM segments WHERE start_ts >= ? AND start_ts < ? AND end_ts >= ? ORDER BY start_ts, id", arguments: [0, 1, 0]).map { $0["detail"] as String }.joined(separator: " ")
    }
    #expect(plan.contains("segments_time") && !plan.contains("SCAN segments"))
}

@Test func aroundGivesTheNearestSegmentsOldestFirstEachWithTheFrameNearestTheMoment() async throws {
    let rig = try Rig()
    let before = try await rig.span("Mail", title: "Draft", from: -280, for: 100, text: "synthetic draft")
    let during = try await rig.span("Safari", title: "Docs", url: "https://example.com/", from: -20, for: 90, text: "synthetic docs")
    _ = try await rig.span("Notes", from: 3_000, for: 60)
    let found = try await rig.store.around(noon + 30, minutes: 5)
    #expect(found.map(\.segmentID) == [before, during] && found.map(\.app) == ["Mail", "Safari"])
    let docs = found[1]
    #expect(docs.windowTitle == "Docs" && docs.url == "https://example.com/" && docs.snippet == "synthetic docs" && docs.start == noon - 20 && docs.end == noon + 70)
    let last = try await rig.store.database.writer.read { db in try Int64.fetchOne(db, sql: "SELECT id FROM frames WHERE segment_id = ? ORDER BY ts DESC LIMIT 1", arguments: [during]) }
    #expect(docs.frameID == last, "the frame at the segment's end is 40 s from the moment, the one at its start 50 s")
    #expect(found[0].frameID != nil)
}

@Test func aroundWidensWithMinutesNeverReachesPastTheLimitAndIsEmptyWhenNothingWasCaptured() async throws {
    let rig = try Rig()
    #expect(try await rig.store.around(noon, minutes: 5).isEmpty)
    for index in 0..<25 { try await rig.span("App\(index)", from: Double(index) * 60, for: 30) }
    let narrow = try await rig.store.around(noon + 600, minutes: 1)
    #expect(narrow.count == 2, "a minute either side of 10:00 reaches the segments at 9:00 to 9:30 only on its edge")
    let wide = try await rig.store.around(noon + 750, minutes: 60)
    #expect(wide.count == TimelineStore.aroundLimit)
    #expect(wide.map(\.start) == wide.map(\.start).sorted())
    let nearest = Set(wide.map(\.app))
    #expect(nearest.contains("App12") && !nearest.contains("App0") && !nearest.contains("App24"))
    #expect(try await rig.store.around(noon + 600, minutes: 0).count >= 1, "minutes below one read as one")
}

@Test func searchPagesWithOffsetInBothTheKeywordAndTheRecentList() async throws {
    let rig = try Rig()
    for index in 0..<6 { try await rig.span("App\(index)", from: Double(index) * 100, for: 50, text: "alpha beta \(index)") }
    let all = try await rig.store.search("alpha", from: nil, to: nil, app: nil, limit: 6, offset: 0).hits.map(\.segmentID)
    #expect(all.count == 6 && Set(all).count == 6)
    let first = try await rig.store.search("alpha", from: nil, to: nil, app: nil, limit: 4, offset: 0).hits.map(\.segmentID)
    let second = try await rig.store.search("alpha", from: nil, to: nil, app: nil, limit: 4, offset: 4).hits.map(\.segmentID)
    #expect(first == Array(all.prefix(4)) && second == Array(all.dropFirst(4)))
    #expect(try await rig.store.search("alpha", from: nil, to: nil, app: nil, limit: 4, offset: 99).hits.isEmpty)
    #expect(try await rig.store.search("alpha", from: nil, to: nil, app: nil, limit: 6).hits.map(\.segmentID) == all, "the old call is the first page")
    let recent = try await rig.store.search("x", from: nil, to: nil, app: nil, limit: 6, offset: 0).hits.map(\.segmentID)
    #expect(recent.count == 6 && recent == recent.sorted(by: >))
    let later = try await rig.store.search("x", from: nil, to: nil, app: nil, limit: 3, offset: 3).hits.map(\.segmentID)
    #expect(later == Array(recent.dropFirst(3)))
    #expect(try await rig.store.search("x", from: nil, to: nil, app: nil, limit: 3, offset: -5).hits.map(\.segmentID) == Array(recent.prefix(3)), "a negative offset reads as none")
}
