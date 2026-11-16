@testable import Rick
import AppKit
import OSLog
import RChat
import RHome
import RStore
import SwiftUI
import XCTest

@MainActor
final class HistoryViewerLayoutTests: XCTestCase {
    private static let essay = (1...40).map { "Paragraph \($0) of a long essay about why the sky is blue, with enough words to wrap over several lines in a narrow panel." }.joined(separator: "\n\n")
    private static let code = "```swift\n" + (1...25).map { "let value\($0) = compute(argument: \($0), another: \"a very long string literal that never wraps because code scrolls sideways, line \($0)\")" }.joined(separator: "\n") + "\n```"

    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-viewer-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    /// Alternating short turns. With `long`, an essay, a code block and a stopped reply with nothing in it sit among them and at the end.
    private func seed(_ chat: ChatStore, turns: Int, long: Bool) async throws -> SessionManager.SegmentSummary {
        let id = try await chat.sessions.beginUserTurn().segmentID
        for index in 0..<turns {
            let user = index % 2 == 0
            let text = long && [5, turns - 2].contains(index) ? Self.essay : long && [9, turns - 4].contains(index) ? Self.code : user ? "reply with just the word one" : "one"
            let stopped = long && [11, turns - 1].contains(index)
            try await chat.sessions.append(role: user ? .user : .assistant, content: stopped ? [] : [.text(text)], status: stopped ? .aborted : .complete)
        }
        let segment = await chat.sessions.segment(id)
        return try XCTUnwrap(segment)
    }

    /// The viewer opened the way Chats opens it: the list first, then the conversation loading in.
    private func open(_ segment: SessionManager.SegmentSummary, in chat: ChatStore, size: CGSize) async throws -> (HistoryFeed, NSHostingView<some View>, NSWindow) {
        let ui = HistoryUIState()
        let host = NSHostingView(rootView: HistoryView(chat: chat, inbox: chat.core.inbox, ui: ui).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        try await settle(host)
        let feed = HistoryFeed(sessions: chat.sessions)
        ui.detail = feed
        ui.detailPosition = ScrollPosition()
        ui.selected = segment
        await feed.reset(.segment(segment.id))
        try await settle(host)
        return (feed, host, window)
    }

    private func settle(_ host: NSView) async throws {
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView != nil { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func isFinite(_ rect: CGRect) -> Bool { [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite) }

    /// Pixels in the scroll area that differ from its background: zero for a blank transcript.
    private func ink(_ host: NSView, in scroll: NSScrollView) -> Int {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return 0 }
        host.cacheDisplay(in: host.bounds, to: rep)
        let area = host.convert(scroll.bounds, from: scroll)
        let background = rep.colorAt(x: Int(area.minX) + 1, y: Int(area.minY) + 1)
        var count = 0
        for y in stride(from: Int(area.minY), to: Int(area.maxY), by: 2) {
            for x in stride(from: Int(area.minX), to: Int(area.maxX), by: 2) where rep.colorAt(x: x, y: y) != background { count += 1 }
        }
        return count
    }

    private func warnings(since start: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start))
            .filter { $0.date >= start }
            .map(\.composedMessage)
            .filter { $0.contains("multiple times per frame") || $0.contains("cycling between") }
    }

    func testAChatOverOnePageOpensWithContentAtEveryPanelSize() async throws {
        for turns in [30, 45] {
            let (chat, root) = try makeChat()
            defer { try? FileManager.default.removeItem(at: root) }
            let segment = try await seed(chat, turns: turns, long: true)
            for size in [CGSize(width: 420, height: 520), CGSize(width: 300, height: 220), CGSize(width: 640, height: 900)] {
                let start = Date()
                let (feed, host, window) = try await open(segment, in: chat, size: size)
                let label = "\(turns) messages at \(size)"
                let scroll = try XCTUnwrap(scrollView(in: host), label)
                let document = try XCTUnwrap(scroll.documentView).frame
                XCTAssertGreaterThanOrEqual(feed.items.count, min(turns, 30), label)
                XCTAssertTrue(isFinite(document), "content frame \(document), \(label)")
                XCTAssertGreaterThan(document.height, scroll.bounds.height, label)
                XCTAssertTrue(scroll.contentView.bounds.minY.isFinite, label)
                XCTAssertGreaterThan(ink(host, in: scroll), 100, "blank transcript, \(label)")
                XCTAssertEqual(try warnings(since: start), [], "layout fed back into itself, \(label)")
                window.orderOut(nil)
            }
        }
    }

    func testScrollingUpLoadsTheOlderPageAndKeepsTheTranscriptDrawn() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let segment = try await seed(chat, turns: 90, long: false)
        let start = Date()
        let (feed, host, window) = try await open(segment, in: chat, size: CGSize(width: 420, height: 338))
        let scroll = try XCTUnwrap(scrollView(in: host))
        XCTAssertEqual(feed.items.count, 30)
        XCTAssertTrue(feed.hasOlder)
        let deadline = ContinuousClock.now + .seconds(10)
        while feed.items.count < 90, ContinuousClock.now < deadline {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 100))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(host)
        }
        XCTAssertEqual(feed.items.count, 90, "every older page arrived")
        XCTAssertTrue(isFinite(try XCTUnwrap(scroll.documentView).frame))
        XCTAssertGreaterThan(ink(host, in: scroll), 100)
        XCTAssertEqual(try warnings(since: start), [], "restoring the scroll position fed layout back into itself")
        window.orderOut(nil)
    }

    func testTheKeeperAnswersAnInsertOnce() {
        let keeper = PrependKeeper()
        keeper.scrolled(to: 300)
        _ = keeper.rowsResized(to: 1000)
        keeper.willInsertAbove()
        XCTAssertEqual(keeper.rowsResized(to: 1900), 1200, "the rows on screen move down by what was inserted above them")
        XCTAssertNil(keeper.rowsResized(to: 2100), "a later pass of the same insert does not scroll again")
    }
}
