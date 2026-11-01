@testable import Rick
import RHome
import AppKit
import RStore
import XCTest

@MainActor
final class AttachCardTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-attach-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func openCard() -> AttachCard {
        let card = AttachCard()
        card.open()
        return card
    }

    func testPicksStayInTheCardUntilAdd() throws {
        let card = openCard()
        card.take([try file("a.txt", Data("hello".utf8))])
        XCTAssertEqual(card.picks.map(\.filename), ["a.txt"])
        XCTAssertTrue(card.canAdd)
    }

    func testUnreadableAndOversizedFilesFailInlineWhileTheRestLoad() throws {
        let card = openCard()
        card.take([try file("ok.txt", Data("fine".utf8)),
                   try file("big.txt", Data(count: AttachmentLoader.maxTextBytes + 1)),
                   try file("bin.dat", Data([0xFF, 0xFE, 0x00]))])
        XCTAssertEqual(card.picks.map(\.filename), ["ok.txt"])
        XCTAssertTrue(card.error?.contains("big.txt") == true && card.error?.contains("bin.dat") == true)
        card.take([try file("next.txt", Data("more".utf8))])
        XCTAssertNil(card.error)
    }

    func testClosingDiscardsPicksAndErrors() throws {
        let card = openCard()
        card.take([try file("a.txt", Data("x".utf8)), try file("b.dat", Data([0xFF, 0x00]))])
        card.close()
        XCTAssertFalse(card.isOpen)
        XCTAssertTrue(card.picks.isEmpty)
        XCTAssertNil(card.error)
        card.open()
        XCTAssertFalse(card.canAdd)
    }

    func testAClosedCardIgnoresLatePicks() throws {
        let card = AttachCard()
        card.take([try file("a.txt", Data("x".utf8))])
        XCTAssertFalse(card.canAdd)
    }

    func testRemoveDropsOnlyThatPick() throws {
        let card = openCard()
        card.take([try file("a.txt", Data("a".utf8)), try file("b.txt", Data("b".utf8))])
        card.remove(card.picks[0].id)
        XCTAssertEqual(card.picks.map(\.filename), ["b.txt"])
    }

    func testAddMovesPicksToTheChatAndShrinksHome() throws {
        let home = RickHome(root: root.appendingPathComponent("home"))
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let card = openCard()
        card.take([try file("a.txt", Data("a".utf8)), try file("b.txt", Data("b".utf8))])
        card.commit(into: chat)
        XCTAssertEqual(chat.attachments.map(\.filename), ["a.txt", "b.txt"])
        XCTAssertFalse(card.isOpen)
        XCTAssertTrue(card.added)
        card.open()
        XCTAssertFalse(card.added)
    }

    func testTheCardKeepsDrawingThroughItsShrinkThenStops() async {
        let card = openCard()
        card.close()
        XCTAssertTrue(card.isMounted)
        await eventually("unmounts after the shrink") { !card.isMounted }
    }

    func testReopeningDuringTheShrinkKeepsTheCardDrawn() async {
        let card = openCard()
        card.close()
        card.open()
        try? await Task.sleep(for: AttachCard.settleTime + .milliseconds(100))
        XCTAssertTrue(card.isMounted)
        XCTAssertTrue(card.isOpen)
    }

    // MARK: - Sheet height and close zone

    func testSheetHeightIsCappedByItsPreferredMaximumAndBySpaceLeft() {
        let row = NotchMetrics.trayHeight
        XCTAssertEqual(AttachCardView.maxHeight(room: 5000, rowHeight: row, bubbleBelow: false), NotchMetrics.attachSheetMaxHeight)
        XCTAssertEqual(AttachCardView.maxHeight(room: row - NotchMetrics.composerButton + 120, rowHeight: row, bubbleBelow: false), 120)
        XCTAssertEqual(AttachCardView.maxHeight(room: row - NotchMetrics.composerButton + 120 + AttachCardView.bubbleHeight + RickLiquid.apartGap,
                                                rowHeight: row, bubbleBelow: true), 120)
        XCTAssertEqual(AttachCardView.maxHeight(room: 10, rowHeight: row, bubbleBelow: true), 0)
    }

    func testTallestHomeStillLeavesTheSheetInsideTheVisibleScreen() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        vm.homeBodyHeight = 100_000
        let composerTop = vm.currentOpenContentSize.height + NotchMetrics.trayGap
        for bubbleBelow in [false, true] {
            let room = vm.attachRoom(composerTop: composerTop, composerWidth: NotchMetrics.composerWidth).below
            let height = AttachCardView.maxHeight(room: room, rowHeight: NotchMetrics.trayHeight, bubbleBelow: bubbleBelow)
            let bottom = composerTop + NotchMetrics.trayHeight - NotchMetrics.composerButton + height
                + (bubbleBelow ? AttachCardView.bubbleHeight + RickLiquid.apartGap : 0)
            XCTAssertLessThanOrEqual(bottom, screen.frame.maxY - screen.visibleFrame.minY)
            if height > 0 { XCTAssertLessThanOrEqual(bottom, vm.windowSize.height - NotchMetrics.shadowPadding) }
        }
        XCTAssertLessThanOrEqual(vm.windowSize.height, max(vm.homeMaxHeight + NotchMetrics.trayGap + vm.trayHeight + NotchMetrics.shadowPadding,
                                                           screen.frame.maxY - screen.visibleFrame.minY))
    }

    func testCloseZoneTakesInTheSheetOnlyWhileTheCardIsMounted() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        let canvas = vm.windowSize
        let corner = CGPoint(x: screen.frame.midX + canvas.width / 2 - NotchMetrics.shadowPadding - 1,
                             y: screen.frame.maxY - canvas.height + NotchMetrics.shadowPadding + 1)
        XCTAssertFalse(vm.trayRect(open: true).contains(corner))
        vm.attachCard.open()
        XCTAssertTrue(vm.trayRect(open: true).contains(corner))
        XCTAssertTrue(vm.trayRect(open: true).contains(CGPoint(x: screen.frame.midX, y: vm.visibleRect(open: true).minY - NotchMetrics.trayGap - 1)))
        vm.attachCard.close()
        XCTAssertTrue(vm.trayRect(open: true).contains(corner), "stays through the shrink")
    }
}
