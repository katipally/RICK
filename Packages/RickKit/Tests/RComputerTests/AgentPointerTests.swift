import Foundation
import Testing
import os
import RChat
@testable import RComputer

private final class RecordingBackend: DriverBackend {
    private let log = OSAllocatedUnfairLock(initialState: [(name: String, arguments: JSONValue)]())
    private let delay: Duration
    private let hold: Bool
    private let fails: Bool
    init(delay: Duration = .zero, hold: Bool = false, fails: Bool = false) { self.delay = delay; self.hold = hold; self.fails = fails }
    var calls: [(name: String, arguments: JSONValue)] { log.withLock { $0 } }
    func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        if hold && name != "move_cursor" { try await Task.sleep(for: .seconds(60)) }
        log.withLock { $0.append((name, arguments)) }
        if fails { throw ChatError.unavailable("down") }
        try await Task.sleep(for: delay)
        return .object([:])
    }
    func cancel() async {}
    func stop() async {}
}

private func settle(until done: @Sendable () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor
@Suite struct AgentPointerTests {
    @Test func aGlideMovesOnlyTheOverlayCursorOfItsOwnSession() async {
        let backend = RecordingBackend()
        let pointer = AgentPointer(host: DriverHost(backend: backend))
        pointer.glide(to: CGPoint(x: 640.5, y: -120))
        await settle { !backend.calls.isEmpty }
        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].name == "move_cursor")
        #expect(backend.calls[0].arguments == .object(["x": .number(640.5), "y": .number(-120), "session": .string("rick-pointer")]))
    }

    @Test func pointsThatArriveMidGlideCollapseToTheNewest() async {
        let backend = RecordingBackend(delay: .milliseconds(80))
        let pointer = AgentPointer(host: DriverHost(backend: backend))
        for x in 1...6 { pointer.glide(to: CGPoint(x: Double(x), y: 0)) }
        await settle { backend.calls.last?.arguments["x"] == .number(6) }
        #expect(backend.calls.last?.arguments["x"] == .number(6))
        #expect(backend.calls.count <= 2)
    }

    @Test func endingTheSessionAfterAMoveEndsItsDriverSessionOnceAndNeverBeforeOne() async {
        let backend = RecordingBackend()
        let pointer = AgentPointer(host: DriverHost(backend: backend))
        pointer.end()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(backend.calls.isEmpty, "a cursor that never moved has no session")
        pointer.glide(to: CGPoint(x: 5, y: 5))
        await settle { !backend.calls.isEmpty }
        pointer.end()
        pointer.end()
        await settle { backend.calls.count >= 2 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(backend.calls.map(\.name) == ["move_cursor", "end_session"])
        #expect(backend.calls[1].arguments == .object(["session": .string("rick-pointer")]))
    }

    @Test func aGlideWaitsForNothingWhileATaskCallIsRunning() async {
        let backend = RecordingBackend(hold: true)
        let host = DriverHost(backend: backend)
        let running = Task { try? await host.call(name: "click", arguments: .object([:])) }
        var busy = false
        for _ in 0..<200 where !busy { busy = await host.isBusy; try? await Task.sleep(for: .milliseconds(5)) }
        #expect(busy)
        let pointer = AgentPointer(host: host)
        pointer.glide(to: CGPoint(x: 1, y: 1))
        try? await Task.sleep(for: .milliseconds(150))
        #expect(backend.calls.allSatisfy { $0.name != "move_cursor" })
        running.cancel()
    }

    @Test func aFailedMoveIsLoggedAndTheNextOneStillRuns() async {
        let backend = RecordingBackend(fails: true)
        let pointer = AgentPointer(host: DriverHost(backend: backend))
        pointer.glide(to: CGPoint(x: 1, y: 1))
        await settle { backend.calls.count == 1 }
        pointer.glide(to: CGPoint(x: 2, y: 2))
        await settle { backend.calls.count == 2 }
        #expect(backend.calls.count == 2)
        let none = AgentPointer(host: DriverHost())
        none.glide(to: CGPoint(x: 1, y: 1))
        pointer.glide(to: CGPoint(x: Double.nan, y: 1))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(backend.calls.count == 2)
    }

    @Test func theHostSaysWhenACallIsInFlight() async {
        let host = DriverHost(backend: RecordingBackend(hold: true))
        #expect(await host.isBusy == false)
        let running = Task { try? await host.call(name: "click", arguments: .object([:])) }
        var busy = false
        for _ in 0..<200 where !busy { busy = await host.isBusy; try? await Task.sleep(for: .milliseconds(5)) }
        #expect(busy)
        running.cancel()
        _ = await running.value
        #expect(await host.isBusy == false)
    }
}
