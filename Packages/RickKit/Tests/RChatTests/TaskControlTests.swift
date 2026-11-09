import Foundation
import Testing
import os
@testable import RChat

@Test func releaseLiftsAHoldAtOnceAndTellsObservers() {
    let control = TaskControl()
    let changes = OSAllocatedUnfairLock(initialState: 0)
    control.observe { changes.withLock { $0 += 1 } }
    #expect(control.pause(TaskControl.chat, .hand))
    #expect(control.hold(for: TaskControl.chat)?.reason == .hand)
    #expect(control.release(TaskControl.chat))
    #expect(control.hold(for: TaskControl.chat) == nil, "the hold is gone the moment Resume returns, not after the quiet timer")
    #expect(changes.withLock { $0 } == 2, "one change for the hold and one for its lift")
    #expect(!control.release(TaskControl.chat), "nothing left to lift")
}

@Test func releaseWakesATurnParkedAtItsCheckpointAndTellsItTheWorldMayHaveChanged() async throws {
    let control = TaskControl()
    control.pause(TaskControl.chat, .hand)
    let parked = Task { try await control.checkpoint(TaskControl.chat, clock: nil) }
    while control.hold(for: TaskControl.chat)?.parked != true { await Task.yield() }
    control.release(TaskControl.chat)
    #expect(try await parked.value)
    #expect(try await control.checkpoint(TaskControl.chat, clock: nil) == false, "a released turn passes straight through")
}

@Test func cancellingAParkedTurnEndsItsWaitWithoutAHandBack() async throws {
    let control = TaskControl()
    control.pause(TaskControl.chat, .hand)
    let parked = Task { try await control.checkpoint(TaskControl.chat, clock: nil) }
    while control.hold(for: TaskControl.chat)?.parked != true { await Task.yield() }
    parked.cancel()
    await #expect(throws: CancellationError.self) { _ = try await parked.value }
    let early = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await control.checkpoint(TaskControl.chat, clock: nil) }
    await #expect(throws: CancellationError.self) { _ = try await early.value }
}
