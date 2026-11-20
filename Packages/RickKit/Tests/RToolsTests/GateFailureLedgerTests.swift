import Foundation
import FoundationModels
import os
@testable import RChat
import Testing
@testable import RTools

@Generable private struct GateArguments { var path: String }

/// A tool that does its work through `ToolGate.run`, which turns a failure into the call's result.
private struct GateTool: Tool {
    let name = "gate_probe"
    let description = "Fixture"
    let gate: ToolGate
    let runs: OSAllocatedUnfairLock<Int>
    let failure: @Sendable (String) -> Error?
    func call(arguments: GateArguments) async throws -> String {
        try await gate.run(name, "read", arguments.path, ask: { nil }) {
            runs.withLock { $0 += 1 }
            if let error = failure(arguments.path) { throw error }
            return "fine"
        }
    }
}

/// One call as the turn loop makes it: inside a scope of its own.
private func asCalled<T: Tool>(_ tool: T, _ path: String) async throws -> String where T.Arguments == GateArguments, T.Output == String {
    try await ToolTrace.CallScope.$current.withValue(ToolTrace.CallScope()) { try await tool.call(arguments: GateArguments(path: path)) }
}

@MainActor @Test func aGateToolThatFailsWithChangingArgumentsIsPausedAfterTheLimit() async throws {
    let h = Harness()
    defer { h.cleanUp() }
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let tool = RecoveringTool(base: GateTool(gate: h.gate, runs: runs) { SoftFailure("no such file \($0)") }, ledger: ToolFailureLedger())
    for number in 0..<ToolFailureLedger.limit { #expect(try await asCalled(tool, "/tmp/\(number)").contains("no such file")) }
    let paused = try await asCalled(tool, "/tmp/another")
    #expect(runs.withLock { $0 } == ToolFailureLedger.limit && paused.contains("Do not call it again"))
}

@MainActor @Test func aSuccessBetweenGateFailuresKeepsTheToolAvailable() async throws {
    let h = Harness()
    defer { h.cleanUp() }
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let tool = RecoveringTool(base: GateTool(gate: h.gate, runs: runs) { $0 == "ok" ? nil : SoftFailure("down") }, ledger: ToolFailureLedger())
    for number in 0..<9 { _ = try? await asCalled(tool, number % 3 == 2 ? "ok" : "/tmp/\(number)") }
    #expect(runs.withLock { $0 } == 9)
}

@MainActor @Test func aDeclinedGateCallIsNotAStrikeAgainstTheTool() async throws {
    let h = Harness()
    defer { h.cleanUp() }
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let tool = RecoveringTool(base: GateTool(gate: h.gate, runs: runs) { _ in ChatError.declined("The user said no.") }, ledger: ToolFailureLedger())
    for number in 0..<(ToolFailureLedger.limit + 2) { _ = try await asCalled(tool, "/tmp/\(number)") }
    #expect(runs.withLock { $0 } == ToolFailureLedger.limit + 2)
}

@MainActor @Test func aToolNestedInAnotherIsCountedByTheInnerLedgerOnly() async throws {
    let h = Harness()
    defer { h.cleanUp() }
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let outer = ToolFailureLedger(), inner = ToolFailureLedger()
    let nested = RecoveringTool(base: RecoveringTool(base: GateTool(gate: h.gate, runs: runs) { SoftFailure("down \($0)") }, ledger: inner), ledger: outer)
    for number in 0..<ToolFailureLedger.limit { _ = try await asCalled(nested, "/tmp/\(number)") }
    #expect(inner.isBlocked("gate_probe") && !outer.isBlocked("gate_probe"))
}

@MainActor @Test func aFailedReadSaysItFailedAndAFailedChangeAddsThatItsEffectsMayBeUnknown() async throws {
    let h = Harness([.allowOnce])
    defer { h.cleanUp() }
    let read = GateTool(gate: h.gate, runs: OSAllocatedUnfairLock(initialState: 0)) { _ in SoftFailure("disk full") }
    #expect(try await asCalled(read, "/tmp/a") == "gate_probe read failed: disk full")
    let change = try await h.gate.run("gate_probe", "write", "x", ask: { Ask("Change x", .reversibleWrite) }) { throw SoftFailure("disk full") }
    #expect(change.hasPrefix("gate_probe write failed: disk full") && change.contains("effects may be unknown") && change.contains("Re-read the current state before retrying"))
}

@MainActor @Test func aCallThatNeverReachedItsBodyIsReportedAsNotRunAndADeclineKeepsItsOwnWords() async throws {
    let h = Harness()
    defer { h.cleanUp() }
    let declined = GateTool(gate: h.gate, runs: OSAllocatedUnfairLock(initialState: 0)) { _ in ChatError.declined("The user said no.") }
    #expect(try await asCalled(declined, "/tmp/a") == "The user said no.")
    let refused = try await h.gate.run("gate_probe", "write", "x", ask: { throw ChatError.invalidRequest("No such folder.") }) { "never" }
    #expect(refused == "Not run: No such folder.")
}
