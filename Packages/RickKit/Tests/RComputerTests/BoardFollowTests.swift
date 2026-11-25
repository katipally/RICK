import CoreGraphics
import os
import Testing
@testable import RComputer

extension BoardAnchor {
    var followed: ElementFollow? { if case .element(let follow) = self { follow } else { nil } }
}

private let start = CGRect(x: 100, y: 100, width: 80, height: 30)
private let t0 = ContinuousClock.now

private func follow(_ rect: CGRect = start) -> ElementFollow { ElementFollow(frame: rect) { rect } }
private func sight(_ id: String, _ follow: ElementFollow, _ rect: CGRect?) -> FollowTracker.Sighting { .init(id: id, token: follow.id, rect: rect) }

@Test func anElementFollowIsEqualByIdAndAnElementAnchorCoversItsFrame() {
    let a = follow(), b = follow()
    #expect(a == a && a != b)
    #expect(BoardGeometry.frame(of: .element(a)) == start)
    #expect(BoardGeometry.frame(of: .element(follow(CGRect(x: CGFloat.nan, y: 0, width: 5, height: 5)))) == .zero)
}

@Test func aMoveOverAPointIsReportedOnceAndJitterIsIgnored() {
    var tracker = FollowTracker()
    let element = follow()
    tracker.add(element, for: "a", at: t0)
    let moved = start.offsetBy(dx: 40, dy: 0)
    let first = tracker.apply([sight("a", element, moved)], at: t0 + .milliseconds(100))
    #expect(first.moved.map(\.frame) == [moved] && first.gone.isEmpty)
    #expect(tracker.apply([sight("a", element, moved.offsetBy(dx: 0.5, dy: -0.5))], at: t0 + .milliseconds(200)).moved.isEmpty)
    #expect(tracker.apply([sight("a", element, moved.insetBy(dx: -3, dy: 0))], at: t0 + .milliseconds(300)).moved.count == 1, "A resize counts as a move")
}

@Test func anElementThatCannotBeReadIsDroppedAfterTheGraceAndAReadInBetweenRestartsIt() {
    var tracker = FollowTracker()
    let element = follow()
    tracker.add(element, for: "a", at: t0)
    #expect(tracker.apply([sight("a", element, nil)], at: t0 + .milliseconds(900)).gone.isEmpty)
    #expect(tracker.apply([sight("a", element, start)], at: t0 + .milliseconds(950)).gone.isEmpty)
    #expect(tracker.apply([sight("a", element, nil)], at: t0 + .milliseconds(1_500)).gone.isEmpty, "Only 550 ms since it was last seen")
    #expect(tracker.apply([sight("a", element, nil)], at: t0 + .milliseconds(1_950)).gone == ["a"])
    #expect(tracker.isEmpty)
}

@Test func aNinthFollowerDropsTheOldestAndRedrawingAnIdDoesNotGrowTheList() {
    var tracker = FollowTracker()
    for index in 0..<9 { tracker.add(follow(), for: "id\(index)", at: t0) }
    #expect(tracker.entries.count == FollowTracker.limit && FollowTracker.limit == 8)
    #expect(tracker.entries.first?.id == "id1" && tracker.entries.last?.id == "id8")
    tracker.add(follow(), for: "id4", at: t0)
    #expect(tracker.entries.count == 8 && tracker.entries.last?.id == "id4")
}

@Test func pollingBacksOffAfterTwoStillSecondsAndSpeedsUpOnAMove() {
    var tracker = FollowTracker()
    let element = follow()
    tracker.add(element, for: "a", at: t0)
    #expect(tracker.interval(at: t0 + .milliseconds(1_900)) == .milliseconds(100))
    #expect(tracker.interval(at: t0 + .seconds(2)) == .milliseconds(250))
    _ = tracker.apply([sight("a", element, start.offsetBy(dx: 9, dy: 0))], at: t0 + .seconds(3))
    #expect(tracker.interval(at: t0 + .milliseconds(3_100)) == .milliseconds(100))
}

@Test func anAnswerForInkThatWasClearedOrRedrawnIsIgnored() {
    var tracker = FollowTracker()
    let old = follow(), new = follow()
    tracker.add(old, for: "a", at: t0)
    tracker.add(new, for: "a", at: t0)
    #expect(tracker.apply([sight("a", old, start.offsetBy(dx: 50, dy: 0))], at: t0 + .milliseconds(100)).moved.isEmpty)
    tracker.remove(["a"])
    #expect(tracker.apply([sight("a", new, start.offsetBy(dx: 50, dy: 0))], at: t0 + .milliseconds(200)).moved.isEmpty && tracker.isEmpty)
}

@Test func withReduceMotionInkIsFullyDrawnBeforeAnythingAnimates() {
    #expect(BoardDrawOn.progress(reached: false, reduceMotion: true) == 1)
    #expect(BoardDrawOn.progress(reached: false, reduceMotion: false) == 0)
    #expect(BoardDrawOn.progress(reached: true, reduceMotion: false) == 1)
}

@MainActor
private func waitFor(_ seconds: Double = 3, _ condition: () -> Bool) async {
    let end = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
}

@MainActor
@Suite struct BoardFollowTests {
    @Test func inkMovesWithItsElementAndPollingStopsWhenTheInkIsCleared() async {
        let board = Board(windows: false)
        let rect = OSAllocatedUnfairLock<CGRect?>(initialState: start)
        board.draw([BoardItem(id: "a", kind: .box, anchor: .element(ElementFollow(frame: start) { rect.withLock { $0 } }))])
        #expect(board.items.first?.anchor == .rect(start) && board.isFollowing)
        let moved = start.offsetBy(dx: 200, dy: 60)
        rect.withLock { $0 = moved }
        await waitFor { board.items.first?.anchor == .rect(moved) }
        #expect(board.items.first?.anchor == .rect(moved))
        board.clearInk()
        #expect(board.items.isEmpty && !board.isFollowing)
    }

    @Test func inkWhoseElementStaysUnreadableIsRemovedAndPollingEnds() async {
        let board = Board(windows: false)
        board.draw([BoardItem(id: "a", kind: .box, anchor: .element(ElementFollow(frame: start) { nil })), BoardItem(id: "b", kind: .arrow, anchor: .rect(start))])
        await waitFor { board.items.count == 1 }
        #expect(board.items.map(\.id) == ["b"] && !board.isFollowing)
        board.clear()
    }

    @Test func aReadThatFinishesAfterTheInkWasClearedOrRedrawnBringsNothingBack() async {
        let board = Board(windows: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let slow = ElementFollow(frame: start) {
            calls.withLock { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(150))
            return start.offsetBy(dx: 300, dy: 0)
        }
        board.draw([BoardItem(id: "a", kind: .box, anchor: .element(slow))])
        await waitFor { calls.withLock { $0 } == 1 }
        board.clear(["a"])
        try? await Task.sleep(for: .milliseconds(400))
        #expect(board.items.isEmpty && !board.isFollowing && calls.withLock { $0 } == 1)

        board.draw([BoardItem(id: "a", kind: .box, anchor: .element(slow))])
        await waitFor { calls.withLock { $0 } == 2 }
        let fixed = CGRect(x: 10, y: 10, width: 20, height: 20)
        board.draw([BoardItem(id: "a", kind: .box, anchor: .rect(fixed))])
        try? await Task.sleep(for: .milliseconds(400))
        #expect(board.items.first?.anchor == .rect(fixed) && !board.isFollowing)
        board.clear()
    }

    @Test func clearingAllInkEndsEveryFollower() async {
        let board = Board(windows: false)
        board.draw((0..<3).map { BoardItem(id: "i\($0)", kind: .circle, anchor: .element(follow())) })
        #expect(board.isFollowing)
        board.clear()
        #expect(!board.isFollowing)
    }
}
