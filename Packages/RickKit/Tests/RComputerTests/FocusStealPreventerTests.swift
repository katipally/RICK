import Foundation
import os
import Testing
@testable import RComputer

private func preventer(prior: pid_t = 1, epoch: @escaping @Sendable () -> Int = { 0 }, userSwitched: @escaping @Sendable () -> Bool = { false }) -> (FocusStealPreventer, OSAllocatedUnfairLock<[pid_t]>) {
    let restored = OSAllocatedUnfairLock(initialState: [pid_t]())
    return (FocusStealPreventer(prior: prior, watch: UndoWatch(epoch: epoch, userSwitched: userSwitched), restore: { pid in restored.withLock { $0.append(pid) } }), restored)
}

@Test func aLaunchedAppsActivationIsUndoneOnceEach() async {
    let (guardian, restored) = preventer()
    async let kept = guardian.hold(launched: 9, for: .seconds(2))
    try? await Task.sleep(for: .milliseconds(50))
    guardian.activated(9)
    guardian.activated(7)
    _ = await kept
    #expect(restored.withLock { $0 } == [1])
}

@Test func anActivationBeforeThePidIsKnownIsUndoneWhenTheLeaseStarts() async {
    let (guardian, restored) = preventer()
    guardian.activated(9)
    #expect(restored.withLock { $0 }.isEmpty)
    _ = await guardian.hold(launched: 9, for: .milliseconds(20))
    #expect(restored.withLock { $0 } == [1])
}

@Test func theUsersOwnSwitchOrARickActivationIsLeftAlone() {
    let switched = preventer(userSwitched: { true })
    switched.0.activated(9)
    #expect(switched.1.withLock { $0 }.isEmpty)
    let counter = OSAllocatedUnfairLock(initialState: 0)
    let rick = UndoWatch(epoch: { counter.withLock { let now = $0; $0 += 1; return now } }, userSwitched: { false })
    #expect(!rick.mayUndo())
}

@Test func aDeclinedUndoEndsTheWatchForGood() {
    let flag = OSAllocatedUnfairLock(initialState: true)
    let watch = UndoWatch(epoch: { 0 }, userSwitched: { flag.withLock { $0 } })
    #expect(!watch.mayUndo())
    flag.withLock { $0 = false }
    #expect(!watch.mayUndo())
}

@Test func undosAreCappedAndAPriorThatIsTheLaunchedAppNeedsNone() async {
    let (guardian, restored) = preventer()
    async let _ = guardian.hold(launched: 9, for: .seconds(2))
    try? await Task.sleep(for: .milliseconds(30))
    for _ in 0..<10 { guardian.activated(9) }
    try? await Task.sleep(for: .milliseconds(100))
    #expect(restored.withLock { $0.count } == FocusStealPreventer.maxUndos)
    let same = preventer(prior: 9)
    #expect(await same.0.hold(launched: 9, for: .milliseconds(1)) == nil)
}
