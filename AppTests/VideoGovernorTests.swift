@testable import Rick
import RLink
import XCTest

final class VideoGovernorTests: XCTestCase {
    private func run(_ governor: inout VideoGovernor, seconds: Int, drops: Int) -> [VideoTier] {
        (0..<seconds).compactMap { _ in governor.decide(sendDrops: drops, feedback: nil) }
    }

    func testTwoPressuredSecondsStepDownOnce() {
        var governor = VideoGovernor(tier: .high)
        XCTAssertNil(governor.decide(sendDrops: 3, feedback: nil), "one pressured second is not enough")
        XCTAssertEqual(governor.decide(sendDrops: 3, feedback: nil), .medium)
        XCTAssertEqual(governor.tier, .medium)
    }

    func testACalmSecondBetweenPressuredOnesRestartsTheCount() {
        var governor = VideoGovernor(tier: .high)
        XCTAssertNil(governor.decide(sendDrops: 3, feedback: nil))
        XCTAssertNil(governor.decide(sendDrops: 0, feedback: nil))
        XCTAssertNil(governor.decide(sendDrops: 3, feedback: nil))
    }

    func testThePhonesReportCountsAsPressure() {
        var governor = VideoGovernor(tier: .high)
        let dropped = VideoFeedback(decodedFps: 30, dropped: 3, lateMs: 0, lastSeq: 1)
        let late = VideoFeedback(decodedFps: 30, dropped: 0, lateMs: 251, lastSeq: 2)
        XCTAssertNil(governor.decide(sendDrops: 0, feedback: dropped))
        XCTAssertEqual(governor.decide(sendDrops: 0, feedback: late), .medium)
    }

    func testTenCalmSecondsStepUpOnce() {
        var governor = VideoGovernor(tier: .low)
        XCTAssertTrue(run(&governor, seconds: 9, drops: 0).isEmpty)
        XCTAssertEqual(governor.decide(sendDrops: 0, feedback: nil), .medium)
    }

    func testTwoChangesAreNeverCloserThanFiveSeconds() {
        var governor = VideoGovernor(tier: .high)
        XCTAssertEqual(run(&governor, seconds: 2, drops: 9), [.medium])
        XCTAssertTrue(run(&governor, seconds: 4, drops: 9).isEmpty, "still pressured, but only 4 seconds since the last change")
        XCTAssertEqual(governor.decide(sendDrops: 9, feedback: nil), .low, "the fifth second")
    }

    func testItNeverGoesBelowLowOrAboveHigh() {
        var down = VideoGovernor(tier: .low)
        XCTAssertTrue(run(&down, seconds: 30, drops: 9).isEmpty)
        XCTAssertEqual(down.tier, .low)
        var up = VideoGovernor(tier: .high)
        XCTAssertTrue(run(&up, seconds: 30, drops: 0).isEmpty)
        XCTAssertEqual(up.tier, .high)
    }

    func testPressureAtTheFloorDoesNotDelayTheClimbBack() {
        var governor = VideoGovernor(tier: .low)
        XCTAssertTrue(run(&governor, seconds: 30, drops: 9).isEmpty)
        XCTAssertTrue(run(&governor, seconds: 9, drops: 0).isEmpty)
        XCTAssertEqual(governor.decide(sendDrops: 0, feedback: nil), .medium)
    }
}
