@testable import Rick
import RHome
import XCTest

@MainActor
final class AwayMonitorTests: XCTestCase {
    private func monitor(idle: TimeInterval, notchOpen: Bool = false) -> AwayMonitor {
        let monitor = AwayMonitor()
        monitor.idleSeconds = { idle }
        monitor.notchOpen = { notchOpen }
        return monitor
    }

    private func rule(minutes: Int) -> PhoneSettings {
        var rule = PhoneSettings()
        rule.awayIdleMinutes = minutes
        return rule
    }

    func testIdleForLongerThanTheSetMinutesIsAway() {
        XCTAssertFalse(monitor(idle: 600).isAway(rule(minutes: 10)))
        XCTAssertTrue(monitor(idle: 601).isAway(rule(minutes: 10)))
        XCTAssertFalse(monitor(idle: 601).isAway(rule(minutes: 30)))
    }

    func testZeroMinutesTurnsTheIdleRuleOff() {
        XCTAssertFalse(monitor(idle: 86_400).isAway(rule(minutes: 0)))
    }

    func testAnOpenNotchMeansTheyAreHere() {
        XCTAssertFalse(monitor(idle: 1_800, notchOpen: true).isAway(rule(minutes: 10)))
    }
}
