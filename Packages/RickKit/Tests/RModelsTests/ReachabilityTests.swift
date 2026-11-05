import Foundation
import Testing
@testable import RModels

/// Feeds `values` to `Reachability.returns` as a network that changes with `gap` between values, and counts what comes out.
private func returns(_ values: [Bool], gap: Duration = .milliseconds(5), settle: Duration = .milliseconds(60)) async -> Int {
    let (changes, feed) = AsyncStream.makeStream(of: Bool.self)
    let out = Reachability.returns(changes, settle: settle)
    Task {
        for value in values { feed.yield(value); try? await Task.sleep(for: gap) }
        try? await Task.sleep(for: settle * 3)
        feed.finish()
    }
    var count = 0
    for await _ in out { count += 1 }
    return count
}

@Test func comingBackOnlineAfterBeingOfflineFiresOnce() async {
    #expect(await returns([true, false, true]) == 1)
    #expect(await returns([false, true]) == 1, "a first value of offline counts as being down")
}

@Test func startingOnlineOrStayingOnlineIsNotAReturn() async {
    #expect(await returns([true]) == 0)
    #expect(await returns([true, true, true]) == 0)
    #expect(await returns([false, false]) == 0)
}

@Test func aConnectionThatFlapsWithinTheSettleTimeFiresOnce() async {
    #expect(await returns([false, true, false, true, false, true]) == 1)
}

@Test func goingOfflineAgainBeforeItSettlesFiresNothing() async {
    #expect(await returns([false, true, false]) == 0)
}

@Test func twoSeparateOutagesFireTwice() async {
    let (changes, feed) = AsyncStream.makeStream(of: Bool.self)
    let out = Reachability.returns(changes, settle: .milliseconds(20))
    Task {
        for value in [false, true] { feed.yield(value) }
        try? await Task.sleep(for: .milliseconds(120))
        for value in [false, true] { feed.yield(value) }
        try? await Task.sleep(for: .milliseconds(120))
        feed.finish()
    }
    var count = 0
    for await _ in out { count += 1 }
    #expect(count == 2)
}
