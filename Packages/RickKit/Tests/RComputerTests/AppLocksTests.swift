import Foundation
import Testing
@testable import RChat
@testable import RComputer

@MainActor private func settle(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { await Task.yield() }
}

@Test @MainActor func differentPidsHoldTheirLocksTogether() async throws {
    let locks = AppLocks()
    let first = try await locks.acquire(pid: 1)
    let second = try await locks.acquire(pid: 2)
    #expect(locks.holding == 2 && locks.waiting == 0)
    first.end(); second.end()
    #expect(locks.holding == 0)
}

@Test @MainActor func oneAppIsServedInArrivalOrder() async throws {
    let locks = AppLocks()
    let held = try await locks.acquire(pid: 1)
    var order: [Int] = []
    let a = Task { @MainActor in let lease = try await locks.acquire(pid: 1); order.append(1); return lease }
    await settle { locks.waiting == 1 }
    let b = Task { @MainActor in let lease = try await locks.acquire(pid: 1); order.append(2); return lease }
    await settle { locks.waiting == 2 }
    #expect(order.isEmpty)
    held.end()
    let first = try await a.value
    #expect(order == [1] && locks.waiting == 1)
    first.end()
    try await b.value.end()
    #expect(order == [1, 2] && locks.holding == 0)
}

@Test @MainActor func anExclusiveWaiterIsABarrierForLaterArrivals() async throws {
    let locks = AppLocks()
    let held = try await locks.acquire(pid: 1)
    var order: [String] = []
    let exclusive = Task { @MainActor in let lease = try await locks.acquireExclusive(); order.append("exclusive"); return lease }
    await settle { locks.waiting == 1 }
    let later = Task { @MainActor in let lease = try await locks.acquire(pid: 2); order.append("pid 2"); return lease }
    await settle { locks.waiting == 2 }
    #expect(order.isEmpty, "pid 2 is free but must not pass the exclusive waiter")
    held.end()
    let whole = try await exclusive.value
    #expect(order == ["exclusive"] && locks.waiting == 1)
    whole.end()
    try await later.value.end()
    #expect(order == ["exclusive", "pid 2"] && locks.holding == 0)
}

@Test @MainActor func aCancelledWaiterLeavesNothingBehind() async throws {
    let locks = AppLocks()
    let held = try await locks.acquire(pid: 1)
    let waiter = Task { @MainActor in try await locks.acquire(pid: 1) }
    await settle { locks.waiting == 1 }
    waiter.cancel()
    do { _ = try await waiter.value; Issue.record("A cancelled waiter must not be granted") } catch { #expect(error is CancellationError) }
    await settle { locks.waiting == 0 }
    #expect(locks.waiting == 0)
    held.end()
    let next = try await locks.acquire(pid: 1)
    #expect(locks.holding == 1)
    next.end()
    let cancelled = Task { @MainActor in try await locks.acquire(pid: 3) }
    cancelled.cancel()
    do { _ = try await cancelled.value; Issue.record("A task cancelled before it waits must not hold the lock") } catch { #expect(error is CancellationError) }
    #expect(locks.holding == 0 && locks.waiting == 0)
}

@Test @MainActor func endingALeaseTwiceNeverFreesANewHolder() async throws {
    let locks = AppLocks()
    let old = try await locks.acquire(pid: 1)
    old.end(); old.end()
    let current = try await locks.acquire(pid: 1)
    old.end()
    let waiter = Task { @MainActor in try await locks.acquire(pid: 1) }
    await settle { locks.waiting == 1 }
    #expect(locks.waiting == 1 && locks.holding == 1, "the second end() of the old lease must not release the new holder")
    current.end()
    try await waiter.value.end()
    #expect(locks.holding == 0)
}
