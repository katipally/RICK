@testable import Rick
import AppKit
import XCTest

@MainActor
final class NotchHoverTests: XCTestCase {
    private final class HoverState { var inside = true }
    func testHoverOutsideVisibleNotchDoesNotOpen() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        vm.hoverEntered(delay: 0.02, isStillHovering: { false })
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(vm.state, .closed)
    }

    func testLeavingBeforeDwellDoesNotOpen() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        let hover = HoverState()
        vm.hoverEntered(delay: 0.05, isStillHovering: { hover.inside })
        hover.inside = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(vm.state, .closed)
    }

    func testHoverInsideVisibleNotchOpensAfterDwell() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        vm.hoverEntered(delay: 0.02, isStillHovering: { true })
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.state == .closed && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(vm.state, .open)
    }

    func testThePointerLetsGoOnlyAfterTheHoldAndNotAtAllIfItReturns() async throws {
        let hover = HoverHold()
        hover.set(true)
        XCTAssertTrue(hover.isOver)
        hover.set(false, hold: .milliseconds(60))
        XCTAssertTrue(hover.isOver, "an exit waits out the hold")
        try await Task.sleep(for: .milliseconds(20))
        hover.set(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(hover.isOver, "coming back inside the hold cancels the exit")
        hover.set(false, hold: .milliseconds(30))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(hover.isOver)
    }

    func testResetLetsGoAtOnceAndStampsTheChange() async throws {
        let hover = HoverHold()
        hover.set(true)
        let entered = hover.changedAt
        try await Task.sleep(for: .milliseconds(5))
        hover.set(false, hold: .seconds(5))
        hover.reset()
        XCTAssertFalse(hover.isOver)
        XCTAssertGreaterThan(hover.changedAt, entered)
    }
}
