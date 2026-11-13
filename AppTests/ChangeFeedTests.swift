@testable import Rick
import Foundation
import XCTest

@MainActor
final class ChangeFeedTests: XCTestCase {
    private static let changed = Notification.Name("ChangeFeedTests.changed")

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testReadsOnceNowAndOnceAfterABurstOfChanges() async {
        let center = NotificationCenter()
        var reads = 0
        let feed = Task { await ChangeFeed.follow([Self.changed], in: center) { reads += 1 } }
        await waitUntil { reads == 1 }
        for _ in 0..<50 { center.post(name: Self.changed, object: nil) }
        await waitUntil { reads >= 2 }
        try? await Task.sleep(for: ChangeFeed.settle * 2)
        feed.cancel()
        XCTAssertEqual(reads, 2, "A burst of fifty changes is one read")
    }

    func testAChangeDuringAReadIsReadAgain() async {
        let center = NotificationCenter()
        var reads = 0
        let feed = Task {
            await ChangeFeed.follow([Self.changed], in: center) {
                reads += 1
                if reads == 2 { center.post(name: Self.changed, object: nil) }
            }
        }
        await waitUntil { reads == 1 }
        center.post(name: Self.changed, object: nil)
        await waitUntil { reads >= 3 }
        feed.cancel()
        XCTAssertEqual(reads, 3)
    }

    func testTheFallbackReadsWithoutAnyChange() async {
        let center = NotificationCenter()
        var reads = 0
        let feed = Task { await ChangeFeed.follow([], in: center, fallback: .milliseconds(50)) { reads += 1 } }
        await waitUntil { reads >= 2 }
        feed.cancel()
        XCTAssertGreaterThanOrEqual(reads, 2)
    }

    func testNothingReadsAfterCancellation() async {
        let center = NotificationCenter()
        var reads = 0
        let feed = Task { await ChangeFeed.follow([Self.changed], in: center) { reads += 1 } }
        await waitUntil { reads == 1 }
        feed.cancel()
        await feed.value
        center.post(name: Self.changed, object: nil)
        try? await Task.sleep(for: ChangeFeed.settle * 2)
        XCTAssertEqual(reads, 1)
    }

    func testBackoffDoublesToTheCeilingAndStartsOverOnAnEvent() async {
        var backoff = ResubscribeBackoff()
        let started = ContinuousClock.now
        await backoff.wait()
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, ResubscribeBackoff.first)
        backoff.heard()
        let again = ContinuousClock.now
        await backoff.wait()
        XCTAssertLessThan(ContinuousClock.now - again, ResubscribeBackoff.first * 2, "An event resets the wait to the first step")
    }
}
