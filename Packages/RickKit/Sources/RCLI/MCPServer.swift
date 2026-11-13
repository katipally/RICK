import Foundation
import os
import RAgents
import RChat
import REngine

/// A stdio MCP server with no tools of its own. It lists and runs Rick's tools through the engine, so every call passes the same approval gate,
/// the same hardline list and the same audit log as a call from Rick's own chat, and no argument can skip any of them.
/// It speaks the current revision (2026-07-28, per-request `_meta`, `server/discover`) and the earlier `initialize` handshake revisions.
actor MCPServer {
    static let modern = "2026-07-28"
    static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let version = "1"
    private static let metaVersion = "io.modelcontextprotocol/protocolVersion", metaClient = "io.modelcontextprotocol/clientInfo"
    /// Longest request line accepted and longest result returned, in characters.
    static let maxLine = 4 << 20
    private static let maxResult = 64_000
    /// The words a refused action's result begins with. A result like that is an error for the client, not an answer.
    private static let refusals = ["Blocked:", "Declined by the user", "No one answered in time"]

    private let env: CLIEnvironment
    private let connect: @Sendable () async throws -> EngineClient
    private let approveOnly: Bool
    private let agentTask: String?
    private let writer = OSAllocatedUnfairLock()
    private var client = "client"
    private var inflight: [String: Task<Void, Never>] = [:]

    /// `approveOnly` serves just the `approve` tool Claude Code calls for a permission prompt, for the task named by `agentTask`.
    init(env: CLIEnvironment, approveOnly: Bool, agentTask: String?, connect: @escaping @Sendable () async throws -> EngineClient) {
        self.env = env; self.approveOnly = approveOnly; self.agentTask = agentTask; self.connect = connect
    }

    /// Reads requests until stdin closes, answers them (calls run side by side, since one may wait minutes for a person), then cancels what is left.
    func run() async -> Exit {
        while let line = await env.readLine() {
            guard !line.isEmpty else { continue }
            guard line.utf8.count <= Self.maxLine, let message = JSONValue.parse(Data(line.utf8)) else { send(error: nil, -32700, "Parse error"); continue }
            await handle(message)
        }
        let rest = Array(inflight.values)
        rest.forEach { $0.cancel() }
        for task in rest { await task.value }
        return Task.isCancelled ? .interrupted : .completed
    }

    private func handle(_ message: JSONValue) async {
        guard let method = message["method"]?.string else { return }
        let id = message["id"]
        let params = message["params"] ?? .object([:])
        guard let id else {
            if method == "notifications/cancelled", let target = params["requestId"] { inflight.removeValue(forKey: target.json)?.cancel() }
            return
        }
        let modern = params["_meta"]?[Self.metaVersion]?.string
        if let name = params["_meta"]?[Self.metaClient]?["name"]?.string ?? params["clientInfo"]?["name"]?.string { client = Self.safe(name) }
        if let modern, !([Self.modern] + Self.legacy).contains(modern) { return send(error: id, -32022, "Unsupported protocol version", data: .object(["supported": .array(([Self.modern] + Self.legacy).map(JSONValue.string)), "requested": .string(modern)])) }
        func reply(_ result: [String: JSONValue]) { send(id, modern == nil ? result : result.merging(["resultType": .string("complete")]) { $1 }) }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"]?.string ?? ""
            reply(["protocolVersion": .string(Self.legacy.contains(asked) ? asked : Self.legacy[0]), "capabilities": Self.capabilities, "serverInfo": Self.serverInfo, "instructions": .string(Self.instructions)])
        case "server/discover":
            reply(["supportedVersions": .array(([Self.modern] + Self.legacy).map(JSONValue.string)), "capabilities": Self.capabilities, "_meta": .object(["io.modelcontextprotocol/serverInfo": Self.serverInfo]), "instructions": .string(Self.instructions)])
        case "ping": reply([:])
        case "tools/list":
            do { reply(["tools": .array(try await list())]) } catch { send(error: id, -32603, error.localizedDescription) }
        case "tools/call":
            guard let name = params["name"]?.string else { return send(error: id, -32602, "tools/call needs a tool name") }
            let key = id.json, arguments = params["arguments"]
            inflight[key] = Task { [self] in
                guard let result = await call(name, arguments) else { return }
                finish(key, id, modern == nil ? result : result.merging(["resultType": .string("complete")]) { $1 })
            }
        default: send(error: id, -32601, "Method not found: \(method)")
        }
    }

    private func finish(_ key: String, _ id: JSONValue, _ result: [String: JSONValue]) {
        if inflight.removeValue(forKey: key) != nil { send(id, result) }
    }

    // MARK: tools

    private static let capabilities: JSONValue = .object(["tools": .object([:])])
    private static let serverInfo: JSONValue = .object(["name": .string("rick"), "version": .string(version)])
    private static let instructions = "Rick's tools. Anything that changes something asks the person at the Mac first, and some actions are always refused."

    private static let approveTool: JSONValue = .object([
        "name": .string("approve"),
        "description": .string("Asks the person at the Mac whether a tool may run. Returns the permission decision as JSON text."),
        "inputSchema": .object(["type": .string("object"), "properties": .object(["tool_name": .object(["type": .string("string")]), "input": .object(["type": .string("object")]), "tool_use_id": .object(["type": .string("string")])]),
                                "required": .array([.string("tool_name"), .string("input")])])
    ])

    private func list() async throws -> [JSONValue] {
        if approveOnly { return [Self.approveTool] }
        let engine = try await connect()
        defer { engine.close() }
        guard case .named(let tools) = try await engine.request(.tools) else { throw EngineError(.internalError, "The engine sent an unexpected reply.") }
        return tools.map { tool in
            .object(["name": .string(tool.name), "description": .string(tool.detail),
                     "inputSchema": tool.schema.flatMap { JSONValue.parse(Data($0.utf8)) } ?? .object(["type": .string("object")])])
        }
    }

    /// Nil when the call was cancelled: a cancelled request gets no answer.
    private func call(_ name: String, _ arguments: JSONValue?) async -> [String: JSONValue]? {
        do {
            let text = approveOnly ? try await approve(name, arguments) : try await run(name, arguments)
            return ["content": .array([.object(["type": .string("text"), "text": .string(String(text.0.prefix(Self.maxResult)))])]), "isError": .bool(text.1)]
        } catch is CancellationError {
            return nil
        } catch {
            // Fails closed: when Rick cannot be asked, nothing runs.
            return ["content": .array([.object(["type": .string("text"), "text": .string("Rick could not be reached, so nothing was done. \(error.localizedDescription)")])]), "isError": .bool(true)]
        }
    }

    /// Runs one Rick tool as its own task so the gate, audit and Notch see it, and returns its result once the task ends.
    private func run(_ name: String, _ arguments: JSONValue?) async throws -> (String, Bool) {
        let engine = try await connect()
        defer { engine.close() }
        guard case .task(let record) = try await engine.request(.toolCall(name: name, json: (arguments ?? .object([:])).json, surface: "mcp:" + client, withdrawOnDisconnect: true)) else { throw EngineError(.internalError, "The engine sent an unexpected reply.") }
        var output = "", failed = false, said = ""
        do {
            for try await envelope in try await engine.subscribe(task: record.id, since: 0).events {
                switch envelope.event {
                case .textSnapshot(let text): output = text
                case .toolFinished(_, _, let status, let result, _): said = result ?? ""; failed = failed || status == .failed
                case .approvalResolved(_, let decision, _): failed = failed || decision == .deny
                case .failed(let message): output = message; failed = true
                case .turnEnded: return Self.verdict(output.isEmpty ? said : output, failed)
                default: break
                }
            }
        } catch {
            if Task.isCancelled { _ = try? await engine.request(.stop(task: record.id)); throw CancellationError() }
            throw error
        }
        throw ClientError.disconnected
    }

    private static func verdict(_ text: String, _ failed: Bool) -> (String, Bool) { (text, failed || refusals.contains { text.hasPrefix($0) }) }

    /// Claude Code's permission prompt tool: allow only if the person (or a standing rule) said so through the approver; anything else denies.
    private func approve(_ name: String, _ arguments: JSONValue?) async throws -> (String, Bool) {
        let decision: JSONValue
        if name == "approve", let task = agentTask, let tool = arguments?["tool_name"]?.string {
            let engine = try await connect()
            defer { engine.close() }
            let input = arguments?["input"] ?? .object([:])
            if case .verdict(let allowed, let message) = try await engine.request(.agentApproval(task: task, tool: tool, input: input.json, toolUseID: arguments?["tool_use_id"]?.string ?? UUID().uuidString)) {
                decision = allowed ? .object(["behavior": .string("allow"), "updatedInput": input]) : .object(["behavior": .string("deny"), "message": .string(message.isEmpty ? "Declined." : message)])
            } else { decision = .object(["behavior": .string("deny"), "message": .string("Rick sent an unexpected reply.")]) }
        } else { decision = .object(["behavior": .string("deny"), "message": .string("Rick cannot tell which task this approval belongs to.")]) }
        return (decision.json, false)
    }

    // MARK: output

    private static func safe(_ name: String) -> String {
        let clean = String(name.unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)) || "-_.".unicodeScalars.contains($0)) }.prefix(32).map(Character.init))
        return clean.isEmpty ? "client" : clean
    }

    private func send(_ id: JSONValue, _ result: [String: JSONValue]) { write(["jsonrpc": .string("2.0"), "id": id, "result": .object(result)]) }

    private func send(error id: JSONValue?, _ code: Int, _ message: String, data: JSONValue? = nil) {
        var body: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        body["data"] = data
        write(["jsonrpc": .string("2.0"), "id": id ?? .null, "error": .object(body)])
    }

    /// One whole line per message, never interleaved: stdout carries nothing but MCP messages.
    private func write(_ message: [String: JSONValue]) {
        guard let data = try? JSONEncoder().encode(JSONValue.object(message)) else { return }
        writer.withLock { env.out(String(decoding: data, as: UTF8.self) + "\n") }
    }
}
