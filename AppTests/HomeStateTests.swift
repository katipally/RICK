@testable import Rick
import AppKit
import Observation
import XCTest

private final class Flag: @unchecked Sendable {
    private(set) var raised = false
    func raise() { raised = true }
}

@MainActor
final class HomeStateTests: XCTestCase {
    private func makeVM() throws -> NotchViewModel { NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first)) }

    func testBrowsingGrowsThePanelByTheHeightAboveTheCurrentTurnAndFollowingTakesItBack() throws {
        let vm = try makeVM()
        let home = vm.home
        home.measured(above: 160)
        XCTAssertEqual(home.historyExtra, 0, "nothing is added while following the latest")
        XCTAssertFalse(vm.showsChatsBar, "a compact reply carries no Chats or New chat bar")
        XCTAssertEqual(vm.chatsBarHeight, 0)
        home.setBrowsing(true)
        home.browsedAway()
        XCTAssertTrue(vm.showsChatsBar, "browsing history brings the bar")
        XCTAssertEqual(vm.chatsBarHeight, NotchViewModel.chatsBarReserve)
        XCTAssertTrue(home.scrolledUp)
        XCTAssertEqual(vm.homeHistoryExtra, 160, "the model holds the one copy")
        XCTAssertEqual(home.historyExtra, 160)
        home.measured(above: 192)
        XCTAssertEqual(vm.homeHistoryExtra, 192, "the extra tracks the history as rows are measured")
        home.followLatest()
        XCTAssertFalse(home.scrolledUp)
        XCTAssertEqual(vm.homeHistoryExtra, 0)
    }

    func testThePanelNeverGrowsByMoreThanTheContentBeyondTheViewport() throws {
        let vm = try makeVM()
        let home = vm.home
        home.measured(above: 300)
        home.viewed(scrollable: 120)
        home.browsedAway()
        XCTAssertEqual(vm.homeHistoryExtra, 120)
        home.measured(above: 500)
        XCTAssertEqual(vm.homeHistoryExtra, 120, "later measurements stay inside the cap")
        home.viewed(scrollable: 900)
        XCTAssertEqual(vm.homeHistoryExtra, 120, "the cap holds while the panel is grown")
        home.followLatest()
        home.viewed(scrollable: 900)
        home.browsedAway()
        XCTAssertEqual(vm.homeHistoryExtra, 500)
    }

    func testThePanelShrinksOnlyOnceTheGestureEndedAtTheBottomWithNoResizeInFlight() async throws {
        let vm = try makeVM()
        let home = vm.home
        home.restDwell = .milliseconds(30)
        home.measured(above: 100)
        home.browsedAway()
        home.settle(userScrolling: true, resizing: false, atBottom: true)
        home.settle(userScrolling: false, resizing: true, atBottom: true)
        home.settle(userScrolling: false, resizing: false, atBottom: false)
        XCTAssertEqual(vm.homeHistoryExtra, 100)
        home.settle(userScrolling: false, resizing: false, atBottom: true)
        XCTAssertEqual(vm.homeHistoryExtra, 100, "the panel waits for the reader to rest")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.homeHistoryExtra, 0)
    }

    func testScrollingAgainBeforeTheRestCancelsTheShrinkAndLaterGesturesNeverResize() async throws {
        let vm = try makeVM()
        let home = vm.home
        home.restDwell = .milliseconds(30)
        home.measured(above: 100)
        home.setBrowsing(true)
        home.browsedAway()
        home.settle(userScrolling: false, resizing: false, atBottom: true)
        home.setBrowsing(true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(vm.homeHistoryExtra, 100)
        home.measured(above: 140)
        home.browsedAway()
        XCTAssertEqual(vm.homeHistoryExtra, 140, "a gesture while grown leaves the size to measurement")
    }

    func testAnUnattachedStateReadsAsFollowing() {
        let home = HomeUIState()
        home.browsedAway()
        home.followLatest()
        XCTAssertEqual(home.historyExtra, 0)
    }

    func testTheGreetingHeightIsOneConstantTheEmptyChatSizesFrom() throws {
        let vm = try makeVM()
        vm.homeBodyHeight = nil
        let empty = vm.openContentSize(for: .chats, chats: .live)
        vm.homeBodyHeight = NotchMetrics.greetingHeight
        XCTAssertEqual(vm.openContentSize(for: .chats, chats: .live), empty)
    }

    func testAFitInsideTheSameStepNeverWritesTheModel() throws {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        vm.fitHomeBody(CGSize(width: 499.1, height: 199.1), scale: 2, animated: false)
        let written = Flag()
        withObservationTracking { _ = (vm.homeBodyHeight, vm.homeBodyWidth) } onChange: { written.raise() }
        vm.fitHomeBody(CGSize(width: 500, height: 200), scale: 2, animated: false)
        XCTAssertFalse(written.raised, "growth smaller than the quantization step is the same size, so nothing re-renders")
        vm.fitHomeBody(CGSize(width: 500, height: 203), scale: 2, animated: false)
        XCTAssertTrue(written.raised)
    }

    func testTheSameHistoryExtraNeverWritesTheModel() throws {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        let written = Flag()
        withObservationTracking { _ = vm.homeHistoryExtra } onChange: { written.raise() }
        vm.setHomeHistoryExtra(0)
        XCTAssertFalse(written.raised)
    }

    func testAStreamingReplyGrowingInSmallStepsResizesThePanelOncePerLineAndSettlesExactly() throws {
        let vm = try makeVM()
        let line: CGFloat = 22
        var writes = 0, last = vm.homeBodyHeight
        var heights: [CGFloat] = []
        for delta in 1...200 {
            let content = 100 + CGFloat(delta) * 3
            vm.home.measured(above: 160)
            vm.home.viewed(scrollable: content)
            vm.fitHomeBody(CGSize(width: 500, height: content), scale: 2, animated: false, minStep: line)
            XCTAssertEqual(vm.homeHistoryExtra, 0, "following never grows the panel by history")
            if vm.homeBodyHeight != last { writes += 1; last = vm.homeBodyHeight; heights.append(content) }
        }
        XCTAssertLessThanOrEqual(writes, 200 * 3 / Int(line) + 2, "one retarget per line of growth, not per delta")
        let shown = try XCTUnwrap(vm.homeBodyHeight)
        XCTAssertLessThan(700 - shown, line, "the panel trails the text by less than a line")
        vm.fitHomeBody(CGSize(width: 500, height: 700), scale: 2, animated: false)
        XCTAssertEqual(vm.homeBodyHeight, 700, "the final fit is exact")
        XCTAssertEqual(heights, heights.sorted(), "the panel never oscillates")
    }

    func testAHiddenBodyFitLandsTheSizeWithoutSpringing() throws {
        let vm = try makeVM()
        vm.fitHomeBody(CGSize(width: 500, height: 301), scale: 2, animated: false)
        XCTAssertEqual(vm.homeBodyHeight, 302, "rounded up to four device pixels")
        XCTAssertEqual(vm.homeBodyWidth, 500)
    }

    func testAModelBoxBuildsItsModelOnceAndOnlyWhenRead() {
        var builds = 0
        let box = LazyModel { builds += 1; return builds }
        XCTAssertEqual(builds, 0, "a discarded box never builds")
        XCTAssertEqual(box.value, 1)
        XCTAssertEqual(box.value, 1)
        XCTAssertEqual(builds, 1)
    }
}
