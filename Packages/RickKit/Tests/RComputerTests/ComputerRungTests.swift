import Foundation
import os
import RChat
import Testing
@testable import RComputer

@Test func anIdenticalRequestJoinsTheOneInFlightAndRunsOnce() async throws {
    let flight = SingleFlight()
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let work: @Sendable () async throws -> ComputerResult = {
        runs.withLock { $0 += 1 }
        try await Task.sleep(for: .milliseconds(50))
        return ComputerResult("done")
    }
    async let first = flight.run(fingerprint: SingleFlight.fingerprint("same"), work)
    async let second = flight.run(fingerprint: SingleFlight.fingerprint("same"), work)
    let results = try await [first, second]
    #expect(results.map(\.text) == ["done", "done"] && runs.withLock { $0 } == 1)
    #expect(SingleFlight.fingerprint("a") != SingleFlight.fingerprint("b") && SingleFlight.fingerprint("a").count == 64)
}

@Test func aRequestThatWaitedTooLongBehindAnotherIsDroppedAsStale() async throws {
    let flight = SingleFlight()
    let slow = Task { try await flight.run(fingerprint: "slow") { try await Task.sleep(for: .milliseconds(300)); return ComputerResult("slow") } }
    try await Task.sleep(for: .milliseconds(30))
    await #expect(throws: SingleFlight.Stale.self) { try await flight.run(fingerprint: "late", wait: .milliseconds(30)) { ComputerResult("late") } }
    #expect(try await slow.value.text == "slow")
    #expect(try await flight.run(fingerprint: "after") { ComputerResult("after") }.text == "after", "the gate is free again")
}

@Test func aPixelGestureIsRefusedForAModelThatCannotSeeScreenshots() async throws {
    let blind = RickComputerDriver(ax: FakeComputerAX(), noVision: true)
    for (tool, args) in [("click", ["x": JSONValue.number(10), "y": .number(10)]), ("drag", ["from_x": .number(1), "from_y": .number(1), "to_x": .number(9), "to_y": .number(9)])] {
        let reply = try await blind.call(tool, args.merging(["pid": .number(5)]) { $1 })
        #expect(ActionReport(reply).code == "no_vision", "\(tool)")
    }
    let sighted = RickComputerDriver(ax: FakeComputerAX())
    let reply = try await sighted.call("click", ["pid": .number(5), "x": .number(10), "y": .number(10)])
    #expect(ActionReport(reply).code != "no_vision")
}
