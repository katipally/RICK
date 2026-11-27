@testable import Rick
import XCTest

@MainActor
final class AwayMonitorTests: XCTestCase {
    private func monitor(idle: TimeInterval, notchOpen: Bool = false) -> AwayMonitor {
        let monitor = AwayMonitor()
        monitor.idleSeconds = { idle }
        monitor.notchOpen = { notchOpen }
        return monitor
    }

    func testIdleForLongerThanTenMinutesIsAway() {
        XCTAssertFalse(monitor(idle: AwayMonitor.idleAfter).isAway)
        XCTAssertTrue(monitor(idle: AwayMonitor.idleAfter + 1).isAway)
    }

    func testAnOpenNotchMeansTheyAreHere() {
        XCTAssertFalse(monitor(idle: AwayMonitor.idleAfter * 3, notchOpen: true).isAway)
    }
}
