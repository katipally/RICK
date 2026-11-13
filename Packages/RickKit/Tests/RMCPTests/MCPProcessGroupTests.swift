import Darwin
import Foundation
import Testing
@testable import RMCP

/// A server that starts a grandchild, records both pids, then never answers.
private func serverScript(ignoringTerm: Bool = false) -> String {
    "\(ignoringTerm ? "trap '' TERM; " : "")sleep 60 & echo \"$$ $!\" > \"$RICK_MCP_STATE_FILE\"; wait"
}

private func fixtureConfig(state: URL, ignoringTerm: Bool = false) -> MCPServerConfig {
    var config = MCPServerConfig(name: "group", transport: .stdio, command: "/bin/sh", args: ["-c", serverScript(ignoringTerm: ignoringTerm)])
    config.env["RICK_MCP_STATE_FILE"] = state.path
    return config
}

private func recordedPIDs(_ state: URL) async throws -> (leader: pid_t, child: pid_t) {
    for _ in 0..<400 {
        if let text = try? String(contentsOf: state, encoding: .utf8) {
            let pids = text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            if pids.count == 2 { return (pids[0], pids[1]) }
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw CancellationError()
}

private func gone(_ pid: pid_t) async -> Bool {
    for _ in 0..<40 { if kill(pid, 0) != 0 && errno == ESRCH { return true }; try? await Task.sleep(for: .milliseconds(50)) }
    return false
}

private func stateFile() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("rick-mcp-group-\(UUID().uuidString)") }

@Test func closeKillsTheServerAndItsGrandchild() async throws {
    let state = stateFile()
    defer { try? FileManager.default.removeItem(at: state) }
    let connection = MCPConnection(config: fixtureConfig(state: state), timeout: .seconds(30))
    let pending = Task { try? await connection.listTools() }
    let pids = try await recordedPIDs(state)
    await connection.close()
    _ = await pending.value
    #expect(await gone(pids.leader), "The server leader must be dead")
    #expect(await gone(pids.child), "The server's own child must not be orphaned")
}

@Test func closeEscalatesToKillWhenTheServerIgnoresTerm() async throws {
    let state = stateFile()
    defer { try? FileManager.default.removeItem(at: state) }
    let connection = MCPConnection(config: fixtureConfig(state: state, ignoringTerm: true), timeout: .seconds(30))
    let pending = Task { try? await connection.listTools() }
    let pids = try await recordedPIDs(state)
    let began = ContinuousClock.now
    await connection.close()
    _ = await pending.value
    #expect(ContinuousClock.now - began < .seconds(3))
    #expect(await gone(pids.leader))
    #expect(await gone(pids.child))
}

@Test func closeIsIdempotent() async throws {
    let state = stateFile()
    defer { try? FileManager.default.removeItem(at: state) }
    let connection = MCPConnection(config: fixtureConfig(state: state), timeout: .seconds(30))
    let pending = Task { try? await connection.listTools() }
    let pids = try await recordedPIDs(state)
    await connection.close()
    let began = ContinuousClock.now
    await connection.close()
    _ = await pending.value
    #expect(ContinuousClock.now - began < .milliseconds(500))
    #expect(await gone(pids.leader))
}

@Test func killAllNowKillsEveryGroupWithoutClosing() async throws {
    let first = stateFile(), second = stateFile()
    defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
    let registry = MCPRegistry()
    var one = fixtureConfig(state: first), two = fixtureConfig(state: second)
    one.name = "one"; two.name = "two"
    await registry.configure([one, two])
    let pending = [Task { try? await registry.tools(server: "one") }, Task { try? await registry.tools(server: "two") }]
    let pids = try await [recordedPIDs(first), recordedPIDs(second)]
    registry.killAllNow()
    for pair in pids {
        #expect(await gone(pair.leader))
        #expect(await gone(pair.child))
    }
    await registry.closeAll()
    for task in pending { _ = await task.value }
}
