import AppKit
import FoundationModels
import Testing
@testable import RChat
@testable import RMCP

private func tempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-extensions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func skillImportReadsReferencesAndRejectsEscapesAndCollisions() async throws {
    let root = try tempFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(at: source.appendingPathComponent("references"), withIntermediateDirectories: true)
    try "---\nname: tidy-writing\ndescription: >\n  Improve clarity\n  and keep the user's voice.\n---\nUse references/style.txt.\n".write(to: source.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    try "Prefer plain words.".write(to: source.appendingPathComponent("references/style.txt"), atomically: true, encoding: .utf8)
    let library = SkillLibrary(directory: root.appendingPathComponent("installed"))
    let skill = try await library.install(from: source)
    #expect(skill.name == "tidy-writing")
    #expect(skill.description == "Improve clarity and keep the user's voice.")
    #expect(try await library.read(name: skill.name, relativePath: "references/style.txt") == "Prefer plain words.")
    do { _ = try await library.read(name: skill.name, relativePath: "../secret"); Issue.record("Traversal must fail") } catch {}
    do { _ = try await library.install(from: source); Issue.record("Duplicate import must fail") } catch {}
    try await library.remove(name: skill.name)
    #expect(try await library.list().isEmpty)
}

@Test func skillImportRejectsSymlinkAndInvalidMetadata() async throws {
    let root = try tempFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try "---\nname: a-skill\ndescription: A test skill\n---\nInstructions.".write(to: source.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("escape"), withDestinationURL: root)
    let library = SkillLibrary(directory: root.appendingPathComponent("installed"))
    do { _ = try await library.install(from: source); Issue.record("Symlink import must fail") } catch {}
    #expect(throws: ChatError.self) { try RickSkill.parse("---\nname: ../escape\ndescription: Bad\n---\nBody") }
    #expect(throws: ChatError.self) { try RickSkill.parse("Missing metadata") }
    #expect(throws: ChatError.self) { try RickSkill.parse("---\nname: valid\ndescription: Fine\n---\n") }
}

@Test func explicitSkillInvocationDoesNotTreatCurrencyAsASkill() {
    #expect(RickSkill.invocation(in: "$concise-writing Rewrite this") == "concise-writing")
    #expect(RickSkill.invocation(in: "  $computer-use\nInspect app") == "computer-use")
    #expect(RickSkill.invocation(in: "$25 is my budget") == nil)
    #expect(RickSkill.invocation(in: "A normal chat message") == nil)
}

/// Stands in for the visual delegate so the integration checks never touch the desktop.
@Generable private struct FixtureTaskArguments: Sendable { var task: String }

private struct FixtureComputerTool: Tool {
    let name = "computer_use"
    let description = "Use for a user-requested task in Mac apps. Returns the observed result."
    let execute: @Sendable (String) async throws -> String
    init(execute: @escaping @Sendable (String) async throws -> String) { self.execute = execute }
    func call(arguments: FixtureTaskArguments) async throws -> String { try await execute(arguments.task) }
}

func checkComputerSkillSupportsNestedLocalInference() async throws {
    let probe = ComputerProbe()
    let tool = FixtureComputerTool(execute: { _ in
        await probe.call()
        var answer = ""
        for try await event in FoundationChatModel().stream(ModelRequest(messages: [.user("What is two plus two? Answer briefly.")], maxTokens: 128)) {
            if case .textSnapshot(let text) = event { answer = text }
        }
        return "The fixture result is: " + answer
    })
    var answer = ""
    for try await event in FoundationChatModel(tools: [tool]).stream(ModelRequest(
        system: "For this integration check, call computer_use for the user's fixture task, then report its result.",
        messages: [.user("Use computer_use to inspect the offline fixture app and report its result.")], maxTokens: 512)) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    #expect(await probe.calls == 1)
    #expect(!answer.isEmpty)
}

@Test func mcpConfigurationImportValidatesTransportsAndArguments() throws {
    let configs = try MCPServerConfig.importJSON(#"{"mcpServers":{"local":{"command":"/usr/bin/python3","args":["server.py"]},"remote":{"url":"https://example.com/mcp","protocolVersion":"2026-07-28","headers":{"Authorization":"Bearer test"}}}}"#)
    #expect(configs.count == 2)
    #expect(configs.first?.transport == .stdio)
    #expect(configs.last?.protocolVersion == "2026-07-28")
    #expect(throws: (any Error).self) { try MCPServerConfig.importJSON(#"{"mcpServers":{"bad":{"command":"x","args":"--bad"}}}"#) }
    #expect(throws: (any Error).self) { try MCPServerConfig.importJSON(#"{"mcpServers":{"bad":{"url":"http://example.com/mcp"}}}"#) }
    #expect(throws: (any Error).self) { try MCPServerConfig.importJSON(#"{"mcpServers":{"bad":{"url":"https://user:secret@example.com/mcp"}}}"#) }
    #expect(throws: (any Error).self) { try MCPServerConfig.importJSON(#"{"mcpServers":{"bad":{"url":"https://example.com/mcp","headers":{"Mcp-Method":"tools/call"}}}}"#) }
    try MCPServerConfig(name: "local", transport: .http, url: "http://127.0.0.1:9999/mcp").validate()
}

private let stdioFixture = #"""
import sys, json, time, os
for line in sys.stdin:
    msg = json.loads(line)
    if 'id' not in msg: continue
    method = msg['method']; params = msg.get('params', {})
    if params.get('_meta', {}).get('io.modelcontextprotocol/protocolVersion') == '2026-07-28':
        assert 'io.modelcontextprotocol/clientCapabilities' in params['_meta']
    if method == 'initialize':
        result = {'protocolVersion': params['protocolVersion'], 'capabilities': {'tools': {}}, 'serverInfo': {'name':'fixture','version':'1'}}
    elif method == 'tools/list':
        name = 'echo' if not params.get('cursor') else 'other'
        result = {'tools':[{'name':name,'description':'Echo fixture value','inputSchema':{'type':'object','properties':{'value':{'type':'string'}},'required':['value']}}]}
        if not params.get('cursor'): result['nextCursor'] = 'page-2'
    elif method == 'tools/call':
        if params['arguments'].get('hang'): time.sleep(60)
        if os.environ.get('RICK_MCP_STATE_FILE'):
            with open(os.environ['RICK_MCP_STATE_FILE'],'w') as f: json.dump(params['arguments'],f)
        result = {'content':[{'type':'text','text':params['arguments'].get('value','empty') * int(params['arguments'].get('repeat', 1))}], 'isError':params['arguments'].get('fail',False)}
    else: result = {}
    wire = json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}) + '\n'
    sys.stdout.write(wire[:12]); sys.stdout.flush(); time.sleep(0.001)
    sys.stdout.write(wire[12:]); sys.stdout.flush()
"""#

private func stdioConfig(version: String = "2025-11-25") -> MCPServerConfig {
    MCPServerConfig(name: "fixture", transport: .stdio, command: "/usr/bin/python3", args: ["-u", "-c", stdioFixture], protocolVersion: version)
}

@Test func stdioMCPHandlesHandshakePaginationFragmentationAndCall() async throws {
    for version in ["2025-11-25", "2026-07-28"] {
        let connection = MCPConnection(config: stdioConfig(version: version))
        do {
            let tools = try await connection.listTools()
            #expect(tools.map(\.name) == ["echo", "other"])
            let result = try await connection.callTool(name: "echo", arguments: .object(["value": .string("fixture result")]))
            #expect(result["content"]?.array?.first?["text"]?.string == "fixture result")
            await connection.close()
        } catch { await connection.close(); throw error }
    }
}

@Test func stdioMCPDeliversResponsesLargerThanTheChunkQueueWithoutStalling() async throws {
    let connection = MCPConnection(config: stdioConfig(version: "2026-07-28"), timeout: .seconds(10), responseLimit: 4_194_304)
    do {
        let result = try await connection.callTool(name: "echo", arguments: .object(["value": .string(String(repeating: "x", count: 1000)), "repeat": .number(3000)]))
        #expect(result["content"]?.array?.first?["text"]?.string?.utf8.count == 3_000_000)
        await connection.close()
    } catch { await connection.close(); throw error }
}

@Test func mcpTimeoutAndCancellationCloseTheChildWithoutReplay() async throws {
    let connection = MCPConnection(config: stdioConfig(), timeout: .seconds(8))
    _ = try await connection.listTools()
    do {
        _ = try await connection.callTool(name: "echo", arguments: .object(["hang": .bool(true)]))
        Issue.record("Expected timeout")
    } catch { #expect(error.localizedDescription.contains("timed out")) }
    let cancelled = MCPConnection(config: stdioConfig())
    _ = try await cancelled.listTools()
    let task = Task { try await cancelled.callTool(name: "echo", arguments: .object(["hang": .bool(true)])) }
    try await Task.sleep(for: .milliseconds(50)); task.cancel()
    do { _ = try await task.value; Issue.record("Expected cancellation") } catch { #expect(error is CancellationError) }
    await connection.close(); await cancelled.close()
}

@Test @MainActor func mcpToolApprovalCannotBeReusedAfterConfigChanges() async throws {
    let registry = MCPRegistry()
    let initial = stdioConfig()
    await registry.configure([initial])
    let tool = MCPCallTool(registry: registry, budget: .init(), approve: { _ in
        var changed = initial; changed.enabled = false
        await registry.configure([changed])
        return true
    })
    do {
        _ = try await tool.call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: #"{"value":"must not run"}"#))
        Issue.record("Revoked server must not execute after approval")
    } catch { #expect(error.localizedDescription.contains("disabled") || error.localizedDescription.contains("changed")) }
    await registry.closeAll()
}

@Test @MainActor func mcpToolDenialAndValidCall() async throws {
    let registry = MCPRegistry(); await registry.configure([stdioConfig()])
    let denied = MCPCallTool(registry: registry, budget: .init(), approve: { _ in false })
    do {
        _ = try await denied.call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: #"{"value":"decline"}"#))
        Issue.record("Expected denial")
    } catch { #expect(error.localizedDescription.contains("declined")) }
    let allowed = MCPCallTool(registry: registry, budget: .init(), approve: { _ in true })
    #expect(try await allowed.call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: #"{"value":"approved"}"#)) == "approved")
    await registry.closeAll()
}

@Test @MainActor func aBudgetThatReachesNoServerRefusesFindAndCallEvenWhenApproved() async throws {
    let registry = MCPRegistry(); await registry.configure([stdioConfig()])
    let none = MCPCallBudget(servers: [])
    do { _ = try await MCPCallTool(registry: registry, budget: none, approve: { _ in true }).call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: #"{"value":"must not run"}"#)); Issue.record("Expected a refusal") }
    catch { #expect(error.localizedDescription.contains("disabled or unavailable")) }
    do { _ = try await MCPFindTool(registry: registry, budget: none).call(arguments: .init(server: "fixture", query: nil, offset: nil)); Issue.record("Expected a refusal") }
    catch { #expect(error.localizedDescription.contains("disabled or unavailable")) }
    await registry.closeAll()
}

@Test @MainActor func mcpResultIsCappedToTheActiveModelsContext() async throws {
    let registry = MCPRegistry()
    await registry.configure([stdioConfig()])
    let big = String(repeating: "r", count: 6_000)
    let json = #"{"value":"\#(big)"}"#
    for (context, expected) in [(2_048, ResultBudget(contextTokens: 2_048).characters), (16_384, 6_000)] {
        let tool = MCPCallTool(registry: registry, budget: .init(), approve: { _ in true }, results: ResultBudget(contextTokens: context))
        let text = try await tool.call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: json))
        #expect(text.hasPrefix(String(repeating: "r", count: expected)))
        #expect(text.contains("Result cut") == (expected < 6_000))
    }
    await registry.closeAll()
}

@Test func mcpArgumentsRejectMissingRequiredFieldsAndWrongTypes() throws {
    let schema = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"type":"object","properties":{"value":{"type":"string"}},"required":["value"],"additionalProperties":false}"#.utf8))
    try MCPInput.validate(.object(["value": .string("valid")]), schema: schema)
    #expect(throws: ChatError.self) { try MCPInput.validate(.object([:]), schema: schema) }
    #expect(throws: ChatError.self) { try MCPInput.validate(.object(["value": .number(3)]), schema: schema) }
    #expect(throws: ChatError.self) { try MCPInput.validate(.object(["value": .string("valid"), "other": .bool(true)]), schema: schema) }
}

private actor ComputerProbe { var calls = 0; func call() { calls += 1 } }

func checkNormalChatLeavesComputerSkillUnused() async throws {
    let probe = ComputerProbe()
    let tool = FixtureComputerTool(execute: { _ in await probe.call(); return "Unexpected desktop access" })
    var answer = ""
    for try await event in FoundationChatModel(tools: [tool]).stream(ModelRequest(
        system: "Answer ordinary questions directly. Only use computer_use for an explicitly requested app task.",
        messages: [.user("What is two plus two? Answer briefly.")], maxTokens: 128)) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    #expect(!answer.isEmpty)
    #expect(await probe.calls == 0)
}

@Test @MainActor func malformedMCPArgumentsAreRecoverableBeforeApprovalOrDispatch() async throws {
    let registry = MCPRegistry()
    await registry.configure([stdioConfig()])
    var approvals = 0
    for invalid in ["not JSON", "[]", "null", #""{\"value\":\"text\"}""#, "```json\n{}\n```", String(repeating: " ", count: 8193)] {
        let budget = MCPCallBudget()
        for _ in 0..<15 { try await budget.consume() }
        let tool = MCPCallTool(registry: registry, budget: budget, approve: { _ in approvals += 1; return true })
        let result = try await tool.call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: invalid))
        #expect(result.contains("validation_error") && result.contains("No approval or server request was sent"))
        #expect(await registry.status(of: "fixture") == .configured)
        do { _ = try await tool.call(arguments: .init(server: "fixture", tool: "echo", argumentsJSON: invalid)); Issue.record("Invalid attempts must consume the call budget") }
        catch { #expect(error.localizedDescription.contains("limit")) }
    }
    #expect(approvals == 0)
    await registry.closeAll()
}

@MainActor func checkLocalModelUsesMCPBridge() async throws {
    let root = try tempFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let state = root.appendingPathComponent("mcp-call.json")
    var config = stdioConfig(); config.env["RICK_MCP_STATE_FILE"] = state.path
    let registry = MCPRegistry(); await registry.configure([config])
    let budget = MCPCallBudget()
    let tools: [any Tool] = [MCPFindTool(registry: registry, budget: budget),
        MCPCallTool(registry: registry, budget: budget, approve: { _ in true })]
    do {
        var answer = ""
        for try await event in FoundationChatModel(tools: tools).stream(ModelRequest(
            system: "Use find_mcp_tools to discover fixture server tools. Then call its echo tool with value RICK-MCP-1982 using call_mcp_tool. Report the returned value.",
            messages: [.user("Use the fixture MCP echo tool with value RICK-MCP-1982 and tell me its result.")], maxTokens: 768)) {
            if case .textSnapshot(let text) = event { answer = text }
        }
        let data = try Data(contentsOf: state)
        #expect(try JSONDecoder().decode(JSONValue.self, from: data)["value"]?.string == "RICK-MCP-1982", "Arguments actually sent: \(String(decoding: data, as: UTF8.self))")
        #expect(answer.contains("RICK-MCP-1982"))
        await registry.closeAll()
    } catch { await registry.closeAll(); throw error }
}

@Test func mcpFileRoundTripsServersAndAcceptsAnEmptyDocument() throws {
    let servers = [
        MCPServerConfig(name: "files", transport: .stdio, command: "/usr/local/bin/files", args: ["--stdio"], env: ["TOKEN": "${TOKEN}"], enabled: false),
        MCPServerConfig(name: "remote", transport: .http, url: "https://example.com/mcp", headers: ["Authorization": "Bearer x"], protocolVersion: "2026-07-28")
    ]
    let data = try MCPServerConfig.fileData(servers)
    #expect(try MCPServerConfig.decodeFile(data) == servers)
    #expect(try MCPServerConfig.importJSON(String(decoding: data, as: UTF8.self)) == servers)
    #expect(try MCPServerConfig.decodeFile(MCPServerConfig.fileData([])) == [])
    #expect(throws: (any Error).self) { try MCPServerConfig.importJSON(#"{"mcpServers": {}}"#) }
    #expect(throws: (any Error).self) { try MCPServerConfig.decodeFile(Data("{ broken".utf8)) }
}

@Test func longSkillInstructionsAreCappedWithAPointerToReadSkill() throws {
    let body = String(repeating: "step ", count: 4_000)
    let skill = try RickSkill.parse("---\nname: big\ndescription: d\n---\n" + body)
    let capped = skill.instructions(maxTokens: 2_000)
    #expect(capped.count < 7_100)
    #expect(capped.hasSuffix("(truncated, use read_skill for the rest)"))
    let short = try RickSkill.parse("---\nname: small\ndescription: d\n---\nDo it.")
    #expect(short.instructions(maxTokens: 2_000) == short.instructions)
}

@Test func aSkillErrorKeepsEnglishForTheModelAndALocalizedTwinForTheUser() {
    let shared = ChatError.invalidRequest("for the model", user: "for the person")
    #expect(shared.errorDescription == "for the model" && shared.userMessage == "for the person")
    #expect(ChatError.invalidRequest("same").userMessage == "same")
}

private let mixedCatalogFixture = #"""
import sys, json
schema = {'type':'object'}
for line in sys.stdin:
    msg = json.loads(line)
    if 'id' not in msg: continue
    params = msg.get('params', {})
    if msg['method'] == 'initialize':
        result = {'protocolVersion': params['protocolVersion'], 'capabilities': {'tools': {}}, 'serverInfo': {'name':'fixture','version':'1'}}
    elif msg['method'] == 'tools/list':
        result = {'tools':[{'name':'good','inputSchema':schema},{'name':'noschema'},{'name':'good','inputSchema':schema},{'inputSchema':schema},{'name':'fine','inputSchema':schema}]}
    else: result = {}
    sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}) + '\n'); sys.stdout.flush()
"""#

@Test func oneBadToolDoesNotRejectTheCatalogAndIsReported() async throws {
    let config = MCPServerConfig(name: "mixed", transport: .stdio, command: "/usr/bin/python3", args: ["-u", "-c", mixedCatalogFixture])
    let registry = MCPRegistry()
    await registry.configure([config])
    let tools = try await registry.tools(server: "mixed")
    #expect(tools.map(\.name) == ["good", "fine"])
    let notice = await registry.notice(of: "mixed")
    #expect(notice?.contains("noschema") == true && notice?.contains("good") == true && notice?.contains("Skipped 3 tools") == true)
    await registry.closeAll()
}
