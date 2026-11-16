@testable import Rick
import AppKit
import XCTest

@MainActor
final class HomePanelHeightTests: XCTestCase {
    func testMaximumLeavesRoomForTheTrayAndMargin() {
        XCTAssertEqual(HomePanelHeight.maximum(visibleHeight: 900, reserve: 120), 780)
    }

    func testMaximumNeverGoesNegative() {
        XCTAssertEqual(HomePanelHeight.maximum(visibleHeight: 80, reserve: 120), 0)
    }

    func testContentBetweenFloorAndMaximumIsKept() {
        XCTAssertEqual(HomePanelHeight.fit(content: 300, floor: 84, maximum: 780), 300)
    }

    func testShortContentDoesNotGrowToFillAnyMinimumBeyondTheFloor() {
        XCTAssertEqual(HomePanelHeight.fit(content: 88, floor: 84, maximum: 780), 88)
        XCTAssertEqual(HomePanelHeight.fit(content: 20, floor: 84, maximum: 780), 84)
    }

    func testLongContentStopsAtTheMaximum() {
        XCTAssertEqual(HomePanelHeight.fit(content: 5000, floor: 84, maximum: 780), 780)
    }

    func testFloorWinsOnADisplayTooSmallForIt() {
        XCTAssertEqual(HomePanelHeight.fit(content: 500, floor: 84, maximum: 50), 84)
    }

    func testPanelHugsAStatusLineAndStopsAtTheDisplayLimit() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        vm.homeBodyHeight = 32
        let status = vm.openContentSize(for: .chats).height
        XCTAssertLessThan(status, 124 + NotchViewModel.chatsBarReserve)
        XCTAssertGreaterThanOrEqual(status, vm.closedNotchSize.height + 2 * NotchMetrics.cornerOpen.bottom)
        vm.homeBodyHeight = 100_000
        XCTAssertEqual(vm.openContentSize(for: .chats).height, vm.panelMaxHeight)
        XCTAssertLessThanOrEqual(vm.panelMaxHeight + NotchMetrics.trayGap + vm.trayHeight + NotchMetrics.shadowPadding, screen.visibleFrame.height)
    }
}
