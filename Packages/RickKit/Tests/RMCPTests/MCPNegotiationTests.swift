import Foundation
import Testing
@testable import RChat
@testable import RMCP

/// A stdio server that appends each method it receives to `$LOG`. `MODERN=1` answers `server/discover`; otherwise it refuses it and answers `initialize` with `$ANSWER`.
private let fixtureScript = #"""
import sys, json, os
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    open(os.environ['LOG'], 'a').write(method + '\n')
    if 'id' not in m: continue
    def out(result=None, error=None):
        msg = {'jsonrpc': '2.0', 'id': m['id']}
        msg.update({'error': error} if error else {'result': result})
        print(json.dumps(msg), flush=True)
    if method == 'server/discover' and os.environ.get('MODERN'):
        out({'supportedVersions': ['2026-07-28', '2025-11-25'], 'capabilities': {'tools': {}}, 'instructions': 'modern'})
    elif method == 'initialize':
        out({'protocolVersion': os.environ['ANSWER'], 'capabilities': {'tools': {}}, 'instructions': 'legacy'})
    elif method == 'tools/list':
        out({'resultType': 'complete', 'tools': [{'name': 'echo', 'description': 'e', 'inputSchema': {'type': 'object'}}]})
    else:
        out(error={'code': -32601, 'message': 'Method not found'})
"""#

private func fixture(_ name: String, modern: Bool = false, answer: String = "2025-11-25", pinned: String? = nil) -> (config: MCPServerConfig, log: URL) {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("rick-mcp-negotiation-\(UUID().uuidString)")
    var config = MCPServerConfig(name: name, transport: .stdio, command: "/usr/bin/python3", args: ["-u", "-c", fixtureScript], protocolVersion: pinned)
    config.env = ["LOG": log.path, "ANSWER": answer]
    if modern { config.env["MODERN"] = "1" }
    return (config, log)
}

private func methods(_ log: URL) -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

@Test func anUnpinnedServerThatAnswersDiscoverSkipsInitialize() async throws {
    let (config, log) = fixture("negotiate-modern", modern: true)
    defer { try? FileManager.default.removeItem(at: log) }
    let connection = MCPConnection(config: config)
    #expect(try await connection.listTools().map(\.name) == ["echo"])
    #expect(await connection.instructions == "modern")
    await connection.close()
    #expect(methods(log) == ["server/discover", "tools/list"])
}

@Test func anUnpinnedServerThatRefusesDiscoverFallsBackAndAcceptsItsOwnSupportedVersion() async throws {
    let (config, log) = fixture("negotiate-legacy", answer: "2025-06-18")
    defer { try? FileManager.default.removeItem(at: log) }
    let connection = MCPConnection(config: config)
    #expect(try await connection.listTools().map(\.name) == ["echo"])
    #expect(await connection.instructions == "legacy")
    await connection.close()
    #expect(methods(log) == ["server/discover", "initialize", "notifications/initialized", "tools/list"])
}

@Test func theNegotiatedVersionIsRememberedForTheNextConnection() async throws {
    let (config, log) = fixture("negotiate-remembered")
    defer { try? FileManager.default.removeItem(at: log) }
    for _ in 0..<2 {
        let connection = MCPConnection(config: config)
        #expect(try await connection.listTools().count == 1)
        await connection.close()
    }
    #expect(methods(log).filter { $0 == "server/discover" }.count == 1)
}

@Test func aPinnedServerNeverProbesAndStillRejectsAnotherVersion() async throws {
    let (config, log) = fixture("negotiate-pinned", answer: "2025-06-18", pinned: "2025-11-25")
    defer { try? FileManager.default.removeItem(at: log) }
    let connection = MCPConnection(config: config)
    await #expect(throws: ChatError.self) { try await connection.listTools() }
    #expect(methods(log) == ["initialize"])
}

@Test func importedEntriesPinOnlyWhenTheyNameAVersion() throws {
    let servers = try MCPServerConfig.importJSON(#"{"mcpServers":{"auto":{"command":"/bin/x"},"legacy":{"command":"/bin/x","protocolVersion":"2025-11-25"},"pinned":{"command":"/bin/x","protocolVersion":"2025-06-18"}}}"#)
    #expect(servers.map(\.pinsProtocol) == [false, false, true])
    #expect(servers.last?.protocolVersion == "2025-06-18")
    let written = String(decoding: try MCPServerConfig.fileData(servers), as: UTF8.self)
    #expect(written.components(separatedBy: "protocolVersion").count == 2)
}

@Test func aMissingCommandNamesItAndHowToGetIt() async throws {
    let cases = [("npx", "npx not found. Install Node.js from nodejs.org"), ("uvx", "uvx not found. Install uv"),
                 ("docker", "docker not found. Install Docker Desktop or OrbStack"), ("rick-no-such-tool", "rick-no-such-tool not found.")]
    for (command, message) in cases {
        let connection = MCPConnection(config: .init(name: "missing", transport: .stdio, command: command), launchEnvironment: ["PATH": "/var/empty"])
        do { _ = try await connection.listTools(); Issue.record("\(command) should not start") }
        catch { #expect(error.localizedDescription.contains(message), "\(error.localizedDescription)") }
    }
}
