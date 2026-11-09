@testable import Rick
import AppKit
import Foundation
import RChat
import RHome
import RModels
import RStore
import RTimeline
import XCTest

@MainActor
final class StuckHelperTests: XCTestCase {
    nonisolated private static let bootHold: TimeInterval = 130
    nonisolated private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func stuck(id: String = "stuck-abc", kind: DigestItem.Kind = .error, quote: String = "error: module foo not found at line 42", count: Int? = 3, app: String = "Terminal",
                       frame: Int64? = 7) -> DigestItem {
        DigestItem(id: id, kind: kind, text: quote, quote: quote, confidence: 0.9, segmentID: 1, frameID: frame, bundleID: "com.example.term", appName: app, time: Self.start, count: count)
    }

    /// A center past its boot hold, so a normal suggestion above the threshold shows.
    private func center() -> ProactiveCenter {
        var environment = ProactiveEnvironment()
        let clock = LockedClock(Self.start)
        environment.now = { clock.now }
        let center = ProactiveCenter(home: nil, settings: { ProactiveSettings() }, environment: environment)
        clock.now = Self.start.addingTimeInterval(Self.bootHold)
        return center
    }

    private final class LockedClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    // MARK: Mapping

    func testAStuckErrorBecomesAQuietStuckSuggestion() throws {
        let s = try XCTUnwrap(StuckHelper.suggestion(for: stuck(), now: Self.start))
        XCTAssertEqual(s.id, "stuck-abc")
        XCTAssertEqual(s.kind, .stuck)
        XCTAssertEqual(s.urgency, .normal)
        XCTAssertEqual(s.audience, .needsYou)
        XCTAssertEqual(s.title, "Stuck on this Terminal error?")
        XCTAssertEqual(s.detail, "error: module foo not found at line 42")
        XCTAssertEqual(s.links.frameId, "7")
        XCTAssertEqual(s.expires, Self.start.addingTimeInterval(1_200))
        XCTAssertEqual(s.actions, [.init(id: "help", label: "Help", role: .primary)])
        XCTAssertEqual(s.primary?.id, StuckHelper.helpAction)
    }

    func testAnUnnamedAppStillReadsWell() throws {
        XCTAssertEqual(try XCTUnwrap(StuckHelper.suggestion(for: stuck(app: ""), now: Self.start)).title, "Stuck on this error?")
    }

    func testConfidenceStartsAtPointSevenAndRisesToPointNine() {
        XCTAssertEqual(StuckHelper.confidence(count: 3), 0.7, accuracy: 1e-9)
        XCTAssertEqual(StuckHelper.confidence(count: nil), 0.7, accuracy: 1e-9)
        XCTAssertEqual(StuckHelper.confidence(count: 1), 0.7, accuracy: 1e-9)
        XCTAssertEqual(StuckHelper.confidence(count: 5), 0.8, accuracy: 1e-9)
        XCTAssertEqual(StuckHelper.confidence(count: 7), 0.9, accuracy: 1e-9)
        XCTAssertEqual(StuckHelper.confidence(count: 500), 0.9, accuracy: 1e-9)
    }

    func testALongOrMultiLineErrorIsCutToOneShortLine() throws {
        let long = String(repeating: "x", count: 400)
        let cut = try XCTUnwrap(StuckHelper.detail(long))
        XCTAssertEqual(cut.count, StuckHelper.detailLimit + 1)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertEqual(StuckHelper.detail("error: one\n  two  "), "error: one   two")
        XCTAssertNil(StuckHelper.detail("  \n "))
    }

    func testThePatternIgnoresNumbersAndSeparatesAppsAndErrorsWithoutHoldingTheText() {
        let a = StuckHelper.pattern(bundleID: "com.example.term", line: "Error: module foo not found at line 42")
        XCTAssertEqual(a, StuckHelper.pattern(bundleID: "com.example.term", line: "error: module foo  not found at line 7"))
        XCTAssertNotEqual(a, StuckHelper.pattern(bundleID: "com.example.other", line: "Error: module foo not found at line 42"))
        XCTAssertNotEqual(a, StuckHelper.pattern(bundleID: "com.example.term", line: "Error: permission denied"))
        XCTAssertTrue(a.hasPrefix("stuck:com.example.term:"))
        XCTAssertFalse(a.contains("module"))
    }

    func testOnlyALiveStuckSignalIsOffered() {
        XCTAssertNil(StuckHelper.suggestion(for: stuck(kind: .openLoop), now: Self.start))
        XCTAssertNil(StuckHelper.suggestion(for: stuck(kind: .deadline), now: Self.start))
        XCTAssertNil(StuckHelper.suggestion(for: stuck(id: "model-found-hash", count: nil), now: Self.start), "an hourly digest error is not a stuck signal")
    }

    // MARK: Subscription

    func testTheStreamFeedsTheEngineAndIgnoresOtherItems() async throws {
        let center = center()
        let (stream, input) = AsyncStream<[DigestItem]>.makeStream()
        let helper = StuckHelper(center: center, now: { Self.start }, items: { stream }, onHelp: { _ in })
        helper.apply(enabled: true)
        input.yield([stuck(kind: .person, count: nil), stuck(id: "stuck-1")])
        let shown = await eventually { center.current != nil }
        XCTAssertTrue(shown)
        XCTAssertEqual(center.current?.id, "stuck-1")
        XCTAssertEqual(center.more, 0)
        helper.stop()
    }

    func testStuckHelperSwitchOffKeepsItFromShowing() async {
        var settings = ProactiveSettings()
        settings.stuckHelper = false
        var environment = ProactiveEnvironment()
        environment.now = { Self.start.addingTimeInterval(Self.bootHold) }
        let center = ProactiveCenter(home: nil, settings: { settings }, environment: environment)
        let decision = center.submit(StuckHelper.suggestion(for: stuck(), now: environment.now())!)
        XCTAssertEqual(decision.outcome, .silent)
        XCTAssertEqual(decision.reason, .source)
        XCTAssertNil(center.current)
    }

    func testStoppingEndsTheSubscriptionAndWithdrawsWhatItOffered() async {
        let center = center()
        let (stream, input) = AsyncStream<[DigestItem]>.makeStream()
        let ended = expectation(description: "stream terminated")
        input.onTermination = { _ in ended.fulfill() }
        let helper = StuckHelper(center: center, now: { Self.start }, items: { stream }, onHelp: { _ in })
        helper.apply(enabled: true)
        input.yield([stuck(id: "stuck-1")])
        let shown = await eventually { center.current != nil }
        XCTAssertTrue(shown)
        helper.apply(enabled: false)
        XCTAssertFalse(helper.isRunning)
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertNil(center.current, "the pill it offered is taken back")
        guard case .terminated = input.yield([stuck(id: "stuck-2")]) else { return XCTFail("nothing listens any more") }
    }

    func testStartingTwiceKeepsOneSubscriptionAndNoStreamMeansNoTask() {
        var made = 0
        let helper = StuckHelper(center: center(), items: { made += 1; return AsyncStream { _ in } }, onHelp: { _ in })
        helper.start(); helper.start()
        XCTAssertEqual(made, 1)
        helper.stop()
        let none = StuckHelper(center: center(), items: { nil }, onHelp: { _ in })
        none.start()
        XCTAssertFalse(none.isRunning)
    }

    // MARK: Help

    func testHelpHandsTheFrameAndTheErrorToTheHandler() async {
        let center = center()
        var received: [StuckHelper.Help] = []
        let helper = StuckHelper(center: center, now: { Self.start }, items: { nil }, onHelp: { received.append($0) })
        helper.offer(stuck(id: "stuck-9"))
        await center.perform("help", on: "stuck-9")
        XCTAssertEqual(received, [.init(frameID: 7, app: "Terminal", line: "error: module foo not found at line 42")])
        XCTAssertNil(center.current)
    }

    func testTheQuestionNamesTheAppAndTheLine() {
        XCTAssertEqual(StuckHelper.question(app: "Terminal", line: "error: x"), "I keep hitting this error in Terminal: error: x. Help me fix it.")
        XCTAssertEqual(StuckHelper.question(app: "", line: "error: x"), "I keep hitting this error: error: x. Help me fix it.")
    }

    func testOnlyALocalRouteSendsAtOnce() {
        XCTAssertTrue(StuckHelper.sendsAtOnce(.local))
        XCTAssertFalse(StuckHelper.sendsAtOnce(.auto))
        XCTAssertFalse(StuckHelper.sendsAtOnce(.pcc))
        XCTAssertFalse(StuckHelper.sendsAtOnce(.cloud(.anthropic)))
    }

    func testTheCloudGateStillDecidesWhatTheFrameDoes() {
        XCTAssertEqual(FrameAttachment.gate(frames: [7], offMac: [], cloudAccess: false), .allow)
        XCTAssertEqual(FrameAttachment.gate(frames: [7], offMac: ["Claude"], cloudAccess: false), .withhold)
        guard case .ask = FrameAttachment.gate(frames: [7], offMac: ["Claude"], cloudAccess: true) else { return XCTFail("a cloud route asks every time") }
    }

    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-stuck-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    private func picture() -> CGImage {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        return context.makeImage()!
    }

    func testAFreshConversationHoldsTheFrameChipAndTheQuestionInTheComposer() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.draft = [.text("old draft")]
        let frame = FrameAttachment.Source(id: 7, time: Self.start, app: "Terminal", image: picture(), stored: true, allowed: true)
        chat.startConversation(asking: StuckHelper.question(app: "Terminal", line: "error: x"), about: frame, sendNow: false)
        let filled = await eventually { chat.draft.timelineFrames == [7] }
        XCTAssertTrue(filled)
        XCTAssertFalse(chat.draft.text.contains("old draft"), "a new conversation, not the old draft")
        XCTAssertTrue(chat.draft.text.contains("frame 7"))
        XCTAssertTrue(chat.draft.text.hasSuffix("I keep hitting this error in Terminal: error: x. Help me fix it."))
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertTrue(chat.messages.isEmpty, "nothing was sent")
    }

    func testAMissingFrameLeavesTheQuestionAloneInTheComposer() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.startConversation(asking: "I keep hitting this error: error: x. Help me fix it.", about: nil, sendNow: false)
        let filled = await eventually { !chat.draft.isBlank }
        XCTAssertTrue(filled)
        XCTAssertEqual(chat.draft.text, "I keep hitting this error: error: x. Help me fix it.")
        XCTAssertTrue(chat.draft.timelineFrames.isEmpty)
    }
}
