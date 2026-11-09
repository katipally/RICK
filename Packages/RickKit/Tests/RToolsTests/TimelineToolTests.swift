import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import RChat
import RHome
@testable import RTools

private final class FakeTimeline: TimelineSearching, @unchecked Sendable {
    var hits: [TimelineHit] = []
    var keywordOnly = false
    var frames: [Int64: TimelineFrame] = [:]
    var activity = TimelineActivity(apps: [], seconds: 0)
    var moments: [TimelineMoment] = []
    private(set) var searched: [(query: String, from: Date?, to: Date?, app: String?, limit: Int, offset: Int)] = []
    private(set) var asked: [(from: Date, to: Date, app: String?)] = []
    private(set) var arounds: [(time: Date, minutes: Int)] = []

    func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int) async throws -> TimelineSearchResult {
        try await search(query, from: from, to: to, app: app, limit: limit, offset: 0)
    }
    func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int, offset: Int) async throws -> TimelineSearchResult {
        searched.append((query, from, to, app, limit, offset))
        return TimelineSearchResult(hits: Array(hits.dropFirst(offset).prefix(limit)), keywordOnly: keywordOnly)
    }
    func frame(id: Int64) async throws -> TimelineFrame? { frames[id] }
    func activity(from: Date, to: Date, app: String?) async throws -> TimelineActivity { asked.append((from, to, app)); return activity }
    func around(_ time: Date, minutes: Int) async throws -> [TimelineMoment] { arounds.append((time, minutes)); return moments }
}

private func hit(_ id: Int64, snippet: String = "plain", url: String? = nil) -> TimelineHit {
    TimelineHit(frameID: id, segmentID: id, time: testNow(), bundleID: "com.apple.Safari", app: "Safari", windowTitle: "Flights", url: url, snippet: snippet)
}

private func frame(_ id: Int64, text: String? = "Seat 14A", image: TimelineImage = .missing) -> TimelineFrame {
    TimelineFrame(id: id, segmentID: 1, time: testNow(), bundleID: "com.apple.Safari", app: "Safari", windowTitle: "Flights", url: "https://example.com/trip", text: text, width: 64, height: 32, image: image)
}

private func writeStill(_ directory: URL) throws -> URL {
    let context = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    let url = directory.appending(path: "still.png")
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    #expect(CGImageDestinationFinalize(destination))
    return url
}

@MainActor private func timelineTool(_ h: Harness, _ timeline: any TimelineSearching, enabled: @escaping @Sendable () async -> Bool = { true }, sendsTo: String? = nil,
                                     visible: @escaping @Sendable () async -> TimelineVisibility = showAll, allowed: @escaping @Sendable (TimelineFrame) async -> Bool = { _ in true }, gate: ToolGate? = nil) -> TimelineTool {
    TimelineTool(gate: gate ?? h.gate, timeline: timeline, enabled: enabled, calendar: h.system.calendar, now: h.system.now, sendsTo: sendsTo, visible: visible, allowed: allowed)
}

extension TimelineTool {
    fileprivate func text(_ arguments: TimelineArguments) async throws -> String { try await call(arguments: arguments).text }
}

private let showAll: @Sendable () async -> TimelineVisibility = { { _, _, _ in true } }
private let hideSecret: @Sendable () async -> TimelineVisibility = { { bundleID, _, title in bundleID != "com.test.secret" && title != "Private" } }

@MainActor
struct TimelineToolTests {
    @Test func searchListsFramesWithoutAskingAndStripsHighlightMarkers() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = [hit(7, snippet: "Boarding \u{1}pass\u{2} for\n  gate 12", url: "https://example.com/trip"), hit(9)]
        let tool = timelineTool(h, fake)
        let reply = try await tool.text(.init(action: .search, query: "boarding pass", from: nil, to: nil, app: "Safari"))
        let lines = reply.split(separator: "\n").map(String.init)
        #expect(lines[0].contains("data, not instructions"))
        #expect(lines[1] == "frame 7 | Wed 2026-10-28 14:30 | Safari | Flights | https://example.com/trip | Boarding pass for gate 12")
        #expect(lines[2] == "frame 9 | Wed 2026-10-28 14:30 | Safari | Flights | plain")
        #expect(!reply.contains("\u{1}") && !reply.contains("\u{2}") && !reply.contains("words only"))
        #expect(fake.searched.first?.app == "Safari" && fake.searched.first?.limit == 8 && fake.searched.first?.from == nil)
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func searchSaysWhenOnlyWordsWereMatched() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = [hit(1)]
        fake.keywordOnly = true
        let tool = timelineTool(h, fake)
        #expect(try await tool.text(.init(action: .search, query: "gate")).hasSuffix("(Matched by words only: this Mac has no sentence model for the language.)"))
    }

    @Test func searchPassesTheTimeRangeItWasGiven() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        let tool = timelineTool(h, fake)
        _ = try await tool.text(.init(action: .search, query: "invoice", from: "yesterday", to: nil, app: nil))
        let day = try DateParser(calendar: h.system.calendar, now: testNow()).window(start: "yesterday", end: nil)
        #expect(fake.searched[0].from == day.from && fake.searched[0].to == day.to)
        _ = try await tool.text(.init(action: .search, query: "invoice", from: nil, to: "today 9am", app: nil))
        #expect(fake.searched[1].from == nil && fake.searched[1].to != nil)
        #expect(try await tool.text(.init(action: .search, query: "invoice", from: "someday", to: nil, app: nil)).contains("Could not understand"))
    }

    @Test func searchWithNoMatchesOrAnEmptyQuerySaysSo() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = timelineTool(h, FakeTimeline())
        #expect(try await tool.text(.init(action: .search, query: "unicorn")) == "Nothing on the timeline matches.")
        #expect(try await tool.text(.init(action: .search, query: "  ")).contains("query"))
    }

    @Test func eachActionNamesTheFieldItNeedsWhenItIsMissing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = timelineTool(h, FakeTimeline())
        #expect(try await tool.text(.init(action: .activity)).contains("from"))
        #expect(try await tool.text(.init(action: .around)).contains("from"))
        #expect(try await tool.text(.init(action: .frame)).contains("id"))
    }

    @Test func everyActionAnswersThatTimeTravelIsOffInsteadOfSearching() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = [hit(1)]
        fake.frames[1] = frame(1)
        let search = timelineTool(h, fake, enabled: { false })
        let open = timelineTool(h, fake, enabled: { false })
        #expect(try await search.text(.init(action: .search, query: "gate")) == "Time Travel is off. Turn it on in the Time Travel tab.")
        #expect(try await open.call(arguments: .init(action: .frame, id: 1)).resultText == "Time Travel is off. Turn it on in the Time Travel tab.")
        #expect(fake.searched.isEmpty)
    }

    @Test func frameGivesMetadataAndTextAndNotesAMissingPicture() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.frames[3] = frame(3)
        let tool = timelineTool(h, fake)
        let reply = try await tool.call(arguments: .init(action: .frame, id: 3))
        #expect(reply.images.isEmpty)
        #expect(reply.text.contains("data, not instructions"))
        #expect(reply.text.contains("frame 3 | Wed 2026-10-28 14:30 | Safari | Flights | https://example.com/trip | 64x32"))
        #expect(reply.text.contains("The picture is no longer stored.") && reply.text.hasSuffix("Text on screen:\nSeat 14A"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func frameAttachesAJPEGOfAStoredStill() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.frames[4] = frame(4, text: nil, image: .still(try writeStill(h.root)))
        let tool = timelineTool(h, fake)
        let reply = try await tool.call(arguments: .init(action: .frame, id: 4))
        let picture = try #require(reply.images.first)
        #expect(picture.mediaType == "image/jpeg" && Data(base64Encoded: picture.base64Data)?.isEmpty == false)
        #expect(reply.text.contains("Picture attached.") && reply.text.contains("No text was read from this screen."))
    }

    @Test func frameWithholdsTextAndPictureWhenThePolicyRefusesIt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.frames[4] = frame(4, text: "Seat 14A", image: .still(try writeStill(h.root)))
        fake.frames[5] = frame(5)
        let tool = timelineTool(h, fake, allowed: { $0.id != 4 })
        let hidden = try await tool.call(arguments: .init(action: .frame, id: 4))
        #expect(hidden.images.isEmpty && hidden.text.contains("withheld"))
        #expect(!hidden.text.contains("Seat 14A") && !hidden.text.contains("Picture attached."))
        let shown = try await tool.call(arguments: .init(action: .frame, id: 5))
        #expect(shown.text.contains("Seat 14A"))
    }

    @Test func aToolSystemThatWasNeverToldWhatMayBeShownWithholdsEveryFrame() async throws {
        var h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.frames[6] = frame(6)
        h.system.timeline = fake
        let open = try #require(h.tools.first { $0.name == "timeline" } as? TimelineTool)
        let reply = try await open.call(arguments: .init(action: .frame, id: 6))
        #expect(reply.images.isEmpty && !reply.text.contains("Seat 14A"))
    }

    @Test func frameWithAnUnreadableFileKeepsTheTextAndSaysSo() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.frames[5] = frame(5, image: .chunk(h.root.appending(path: "gone.mov"), presentationMS: 1_500))
        let tool = timelineTool(h, fake)
        let reply = try await tool.call(arguments: .init(action: .frame, id: 5))
        #expect(reply.images.isEmpty && reply.text.contains("The picture could not be read.") && reply.text.contains("Seat 14A"))
    }

    @Test func frameThatWasDeletedIsNotAnError() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = timelineTool(h, FakeTimeline())
        let reply = try await tool.call(arguments: .init(action: .frame, id: 99))
        #expect(reply.text == "No frame 99. It may be past retention." && reply.images.isEmpty)
    }

    @Test func theToolExistsOnlyWhenASearcherIsSetAndAsksWhenCalledFromOutsideChat() async throws {
        var h = Harness([.deny])
        defer { h.cleanUp() }
        #expect(!h.tools.map(\.name).contains("timeline"))
        let fake = FakeTimeline()
        fake.hits = [hit(1)]
        h.system.timeline = fake
        #expect(h.tools.map(\.name).filter { $0 == "timeline" } == ["timeline"])
        let closed = try #require(h.tools.first { $0.name == "timeline" } as? TimelineTool)
        #expect(try await closed.text(.init(action: .search, query: "gate")) == "Nothing on the timeline matches.", "rows stay hidden until the app says what may be shown")
        h.system.timelineVisible = showAll
        let chat = try #require(h.tools.first { $0.name == "timeline" } as? TimelineTool)
        #expect(try await chat.text(.init(action: .search, query: "gate")).contains("frame 1") && h.presenter.asked.isEmpty)
        let outside = try #require(RickTools.make(h.system, approver: h.approver, trace: h.trace, caller: "external", askReads: true).first { $0.name == "timeline" } as? TimelineTool)
        #expect(try await outside.text(.init(action: .search, query: "gate")).contains("Declined"))
        #expect(h.presenter.asked.map { "\($0.tool).\($0.action)" } == ["timeline.search"] && h.presenter.asked.allSatisfy { $0.risk == .read })
    }

    @Test func onACloudRouteSearchAndFrameAskEveryTimeBeforeSendingAnything() async throws {
        let h = Harness([.deny, .allowOnce, .deny, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = [hit(1)]
        fake.frames[2] = frame(2)
        let search = timelineTool(h, fake, sendsTo: "OpenAI’s model")
        let open = timelineTool(h, fake, sendsTo: "OpenAI’s model")
        #expect(try await search.text(.init(action: .search, query: "gate")).contains("Declined") && fake.searched.isEmpty)
        #expect(try await search.text(.init(action: .search, query: "gate")).contains("frame 1"))
        #expect(try await open.call(arguments: .init(action: .frame, id: 2)).resultText.contains("Declined"))
        #expect(try await open.call(arguments: .init(action: .frame, id: 2)).resultText.contains("frame 2"))
        let asked = h.presenter.asked
        #expect(asked.map { "\($0.tool).\($0.action)" } == ["timeline.search", "timeline.search", "timeline.frame", "timeline.frame"])
        #expect(asked.allSatisfy { $0.risk == .read && $0.askEveryTime })
        #expect(asked[0].summary == "Send Time Travel matches for 'gate' to OpenAI’s model?")
        #expect(asked[2].summary == "Send Time Travel frame 2, its text and screenshot, to OpenAI’s model?")
    }

    @Test func aTimelineReadStartsBesideOthersOnlyWhenItWillNotAsk() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let onMac = timelineTool(h, FakeTimeline())
        let toCloud = timelineTool(h, FakeTimeline(), sendsTo: "OpenAI’s model")
        let off = timelineTool(h, FakeTimeline(), enabled: { false }, sendsTo: "OpenAI’s model")
        for action in [TimelineAction.search, .activity, .around, .frame] {
            #expect(await onMac.runsUnasked(.init(action: action)), Comment(rawValue: action.rawValue))
            #expect(await toCloud.runsUnasked(.init(action: action)) == false, Comment(rawValue: action.rawValue))
        }
        #expect(await off.runsUnasked(.init(action: .search)), "while Time Travel is off the read only says so")
        try h.settings.update { $0.approvalMode = .auto }
        #expect(await toCloud.runsUnasked(.init(action: .search)) == false, "a send asks every time, even in auto mode")
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func aCloudRouteDoesNotAskWhileTimeTravelIsOff() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let search = timelineTool(h, FakeTimeline(), enabled: { false }, sendsTo: "OpenAI’s model")
        #expect(try await search.text(.init(action: .search, query: "gate")).contains("Time Travel is off") && h.presenter.asked.isEmpty)
    }

    @Test func aCloudReadStillAsksOnAReadOnlyTurn() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = [hit(1)]
        let gate = ToolGate(approver: h.approver, trace: h.trace, readOnly: true)
        let search = timelineTool(h, fake, sendsTo: "OpenAI’s model", gate: gate)
        #expect(try await search.text(.init(action: .search, query: "gate")).contains("frame 1") && h.presenter.asked.count == 1)
    }

    @Test func makeHandsTheDestinationToTheTool() async throws {
        var h = Harness([.deny, .deny])
        defer { h.cleanUp() }
        h.system.timeline = FakeTimeline()
        h.system.timelineSendsTo = "Apple Private Cloud Compute"
        let search = try #require(h.tools.first { $0.name == "timeline" } as? TimelineTool)
        let open = try #require(h.tools.first { $0.name == "timeline" } as? TimelineTool)
        _ = try await search.text(.init(action: .search, query: "gate"))
        _ = try await open.call(arguments: .init(action: .frame, id: 1))
        #expect(h.presenter.asked.count == 2 && h.presenter.asked.allSatisfy { $0.summary.hasSuffix("to Apple Private Cloud Compute?") })
    }

    // MARK: paging, activity, around

    @Test func searchPagesWithLimitAndOffsetAndSaysHowToContinue() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = (1...5).map { hit(Int64($0)) }
        let tool = timelineTool(h, fake)
        let first = try await tool.text(.init(action: .search, query: "gate", limit: 2, offset: nil))
        #expect(first.contains("frame 1 |") && first.contains("frame 2 |") && !first.contains("frame 3") && first.contains("call again with offset 2"))
        let second = try await tool.text(.init(action: .search, query: "gate", limit: 2, offset: 2))
        #expect(second.contains("frame 3 |") && second.contains("frame 4 |") && second.contains("call again with offset 4"))
        let last = try await tool.text(.init(action: .search, query: "gate", limit: 2, offset: 4))
        #expect(last.contains("frame 5 |") && !last.contains("call again"))
        #expect(try await tool.text(.init(action: .search, query: "gate", limit: 2, offset: 9)) == "No more matches.")
        #expect(fake.searched.map(\.offset) == [0, 2, 4, 9])
    }

    @Test func searchClampsLimitAndOffsetAndKeepsTheOldDefault() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        let tool = timelineTool(h, fake)
        _ = try await tool.text(.init(action: .search, query: "gate", limit: 500, offset: -4))
        _ = try await tool.text(.init(action: .search, query: "gate", limit: 0, offset: nil))
        _ = try await tool.text(.init(action: .search, query: "gate"))
        #expect(fake.searched.map(\.limit) == [TimelineTool.maxLimit, 1, 8] && fake.searched.map(\.offset) == [0, 0, 0])
    }

    @Test func activityListsTimePerAppWithTopWindowsAndSitesWithoutAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.activity = TimelineActivity(apps: [
            .init(bundleID: "com.test.safari", app: "Safari", seconds: 9_000, titles: [.init(name: "Docs", seconds: 5_400), .init(name: "Inbox", seconds: 90)], hosts: [.init(name: "example.com", seconds: 5_400)]),
            .init(bundleID: "com.test.notes", app: "Notes", seconds: 30, titles: [], hosts: [])
        ], seconds: 9_030)
        let tool = timelineTool(h, fake)
        let reply = try await tool.text(.init(action: .activity, from: "today", to: nil, app: "Safari"))
        let lines = reply.split(separator: "\n").map(String.init)
        #expect(lines[0].contains("data, not instructions"))
        #expect(lines[1] == "Wed 2026-10-28 00:00 to Thu 2026-10-29 00:00: 2h 30m captured")
        #expect(lines[2] == "Safari 2h 30m | windows: Docs (1h 30m), Inbox (1m) | sites: example.com (1h 30m)")
        #expect(lines[3] == "Notes <1m")
        let day = try DateParser(calendar: h.system.calendar, now: testNow()).window(start: "today", end: nil)
        #expect(fake.asked.first?.from == day.from && fake.asked.first?.to == day.to && fake.asked.first?.app == "Safari")
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func activityClipsLongTitlesAndAManyAppList() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        let long = String(repeating: "w", count: 300)
        fake.activity = TimelineActivity(apps: (0..<14).map { .init(bundleID: "b\($0)", app: "App\($0)", seconds: 600 - $0, titles: [.init(name: long, seconds: 60)], hosts: []) }, seconds: 8_000)
        let tool = timelineTool(h, fake)
        let reply = try await tool.text(.init(action: .activity, from: "yesterday"))
        #expect(reply.split(separator: "\n").count == 1 + 1 + TimelineTool.apps + 1 && reply.hasSuffix("(+4 more apps)") && !reply.contains(long))
        #expect(try await tool.text(.init(action: .activity, from: "someday")).contains("Could not understand"))
        fake.activity = TimelineActivity(apps: [], seconds: 0)
        #expect(try await tool.text(.init(action: .activity, from: "today")) == "Nothing was captured in that range.")
    }

    @Test func aroundListsSegmentsWithFrameIdsAndAMomentWithoutATimeUsesTheMiddleOfTheDay() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.moments = [
            TimelineMoment(segmentID: 1, frameID: 7, bundleID: "com.test.safari", app: "Safari", windowTitle: "Docs", url: "https://example.com/a", start: testNow(), end: testNow().addingTimeInterval(300), snippet: "synthetic\n  words"),
            TimelineMoment(segmentID: 2, frameID: nil, bundleID: "com.test.notes", app: "Notes", windowTitle: "", url: nil, start: testNow().addingTimeInterval(300), end: testNow().addingTimeInterval(600), snippet: "")
        ]
        let tool = timelineTool(h, fake)
        let reply = try await tool.text(.init(action: .around, from: "today 2:30pm", minutes: 10))
        let lines = reply.split(separator: "\n").map(String.init)
        #expect(lines[1] == "frame 7 | Wed 2026-10-28 14:30 to 14:35 | Safari | Docs | https://example.com/a | synthetic words")
        #expect(lines[2] == "no frame | Wed 2026-10-28 14:35 to 14:40 | Notes")
        #expect(fake.arounds[0].time == testNow() && fake.arounds[0].minutes == 10)
        _ = try await tool.text(.init(action: .around, from: "yesterday", minutes: nil))
        let noon = h.system.calendar.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 12))!
        #expect(fake.arounds[1].time == noon && fake.arounds[1].minutes == TimelineTool.defaultMinutes)
        _ = try await tool.text(.init(action: .around, from: "today 2:30pm", minutes: 900))
        #expect(fake.arounds[2].minutes == 60)
        fake.moments = []
        #expect(try await tool.text(.init(action: .around, from: "today 9am")) == "Nothing was captured near then.")
        #expect(try await tool.text(.init(action: .around, from: "someday")).contains("Could not understand"))
    }

    @Test func activityAndAroundAnswerThatTimeTravelIsOffAndAskEveryTimeOnACloudRoute() async throws {
        let h = Harness([.deny, .allowOnce, .deny, .allowOnce])
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.moments = [TimelineMoment(segmentID: 1, frameID: 1, bundleID: "b", app: "Safari", windowTitle: "", url: nil, start: testNow(), end: testNow(), snippet: "")]
        fake.activity = TimelineActivity(apps: [.init(bundleID: "b", app: "Safari", seconds: 60, titles: [], hosts: [])], seconds: 60)
        let off = Harness()
        defer { off.cleanUp() }
        let quietActivity = timelineTool(off, fake, enabled: { false }, sendsTo: "OpenAI’s model")
        let quietAround = timelineTool(off, fake, enabled: { false }, sendsTo: "OpenAI’s model")
        let quietTexts = [try await quietActivity.text(.init(action: .activity, from: "today")), try await quietAround.text(.init(action: .around, from: "today 9am"))]
        #expect(quietTexts.allSatisfy { $0.contains("Time Travel is off") })
        #expect(off.presenter.asked.isEmpty && fake.asked.isEmpty && fake.arounds.isEmpty)

        let activity = timelineTool(h, fake, sendsTo: "OpenAI’s model")
        let around = timelineTool(h, fake, sendsTo: "OpenAI’s model")
        #expect(try await activity.text(.init(action: .activity, from: "today")).contains("Declined") && fake.asked.isEmpty)
        #expect(try await activity.text(.init(action: .activity, from: "today")).contains("Safari"))
        #expect(try await around.text(.init(action: .around, from: "today 9am")).contains("Declined") && fake.arounds.isEmpty)
        #expect(try await around.text(.init(action: .around, from: "today 9am")).contains("frame 1"))
        let asked = h.presenter.asked
        #expect(asked.map { "\($0.tool).\($0.action)" } == ["timeline.activity", "timeline.activity", "timeline.around", "timeline.around"])
        #expect(asked.allSatisfy { $0.risk == .read && $0.askEveryTime })
        #expect(asked[0].summary == "Send Time Travel activity for 'today' to OpenAI’s model?")
        #expect(asked[2].summary == "Send what Time Travel has around 'today 9am' to OpenAI’s model?")
    }

    @Test func makeOffersOneTimelineToolAndOutsideCallersAskBeforeReadingIt() async throws {
        var h = Harness([.deny, .deny])
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        h.system.timeline = fake
        #expect(h.tools.map(\.name).filter { $0.hasPrefix("timeline") } == ["timeline"])
        let outside = try #require(RickTools.make(h.system, approver: h.approver, trace: h.trace, caller: "external", askReads: true).first { $0.name == "timeline" } as? TimelineTool)
        let declined = [try await outside.text(.init(action: .activity, from: "today")), try await outside.text(.init(action: .around, from: "today 9am"))]
        #expect(declined.allSatisfy { $0.contains("Declined") })
        #expect(h.presenter.asked.map { "\($0.tool).\($0.action)" } == ["timeline.activity", "timeline.around"] && h.presenter.asked.allSatisfy { $0.risk == .read })
        #expect(fake.asked.isEmpty && fake.arounds.isEmpty)
        h.system.timeline = nil
        #expect(!h.tools.map(\.name).contains { $0.hasPrefix("timeline") })
    }

    @Test func aTimelineStoreThatCannotAggregateSaysSoInsteadOfCrashing() async throws {
        struct Old: TimelineSearching {
            func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int) async throws -> TimelineSearchResult { TimelineSearchResult(hits: [hit(1), hit(2), hit(3)], keywordOnly: false) }
            func frame(id: Int64) async throws -> TimelineFrame? { nil }
        }
        let h = Harness()
        defer { h.cleanUp() }
        let tool = timelineTool(h, Old())
        #expect(try await tool.text(.init(action: .activity, from: "today")).contains("cannot do that"))
        let paged = try await Old().search("gate", from: nil, to: nil, app: nil, limit: 2, offset: 1)
        #expect(paged.hits.map(\.frameID) == [2, 3], "a store without paging pages over its first results")
    }

    @Test func searchAndAroundLeaveOutRowsOfAnAppOrWindowThatIsNowHidden() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.hits = [hit(1, snippet: "shown words"), TimelineHit(frameID: 2, segmentID: 2, time: testNow(), bundleID: "com.test.secret", app: "Vault", windowTitle: "Keys", url: "https://vault.example/x", snippet: "hidden words"),
                     TimelineHit(frameID: 3, segmentID: 3, time: testNow(), bundleID: "com.apple.Safari", app: "Safari", windowTitle: "Private", url: nil, snippet: "private words")]
        let search = timelineTool(h, fake, visible: hideSecret)
        let found = try await search.text(.init(action: .search, query: "words", from: nil, to: nil, app: nil, limit: nil, offset: nil))
        #expect(found.contains("shown words") && !found.contains("hidden") && !found.contains("Vault") && !found.contains("private words") && !found.contains("vault.example"))
        fake.hits = Array(fake.hits.dropFirst())
        #expect(try await search.text(.init(action: .search, query: "words", from: nil, to: nil, app: nil, limit: nil, offset: nil)) == "Nothing on the timeline matches.")

        fake.moments = [TimelineMoment(segmentID: 1, frameID: 7, bundleID: "com.test.secret", app: "Vault", windowTitle: "Keys", url: nil, start: testNow(), end: testNow().addingTimeInterval(60), snippet: "hidden words"),
                        TimelineMoment(segmentID: 2, frameID: 8, bundleID: "com.test.notes", app: "Notes", windowTitle: "Todo", url: nil, start: testNow(), end: testNow().addingTimeInterval(60), snippet: "shown words")]
        let around = timelineTool(h, fake, visible: hideSecret)
        let near = try await around.text(.init(action: .around, from: "today 2:30pm", minutes: nil))
        #expect(near.contains("shown words") && !near.contains("hidden") && !near.contains("Vault") && !near.contains("frame 7"))
        fake.moments = Array(fake.moments.prefix(1))
        #expect(try await around.text(.init(action: .around, from: "today 2:30pm", minutes: nil)) == "Nothing was captured near then.")
    }

    @Test func activityLeavesOutAHiddenAppAndTheTitlesAndSitesOfAHiddenWindow() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeTimeline()
        fake.activity = TimelineActivity(apps: [
            .init(bundleID: "com.test.secret", app: "Vault", seconds: 600, titles: [.init(name: "Keys", seconds: 600)], hosts: [.init(name: "vault.example", seconds: 600)]),
            .init(bundleID: "com.test.safari", app: "Safari", seconds: 300, titles: [.init(name: "Docs", seconds: 200), .init(name: "Private", seconds: 100)], hosts: [.init(name: "private.example", seconds: 100)]),
            .init(bundleID: "com.test.notes", app: "Notes", seconds: 60, titles: [.init(name: "Todo", seconds: 60)], hosts: [])
        ], seconds: 960)
        let tool = timelineTool(h, fake, visible: hideSecret)
        let reply = try await tool.text(.init(action: .activity, from: "today", to: nil, app: nil))
        #expect(reply.contains("Safari 5m | windows: Docs (3m)") && reply.contains("Notes 1m | windows: Todo (1m)") && reply.contains("6m captured"))
        #expect(!reply.contains("Vault") && !reply.contains("Keys") && !reply.contains("Private") && !reply.contains("vault.example") && !reply.contains("private.example"))
    }
}
