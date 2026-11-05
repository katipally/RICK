import Foundation
import RChat
import RHome
import Darwin

private final class MCPRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Auth headers and local-service requests must not silently change origin.
        guard let old = response.url, let new = request.url,
              old.scheme == new.scheme, old.host == new.host, old.port == new.port else { completionHandler(nil); return }
        completionHandler(request)
    }
}

public actor MCPConnection {
    private let config: MCPServerConfig
    private let timeout: Duration
    private let launchEnvironment: [String: String]?
    private let responseLimit: Int
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var errorOutput: FileHandle?
    private var reader: Task<Void, Never>?
    private var buffer = Data()
    private var scanned = 0
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var sessionID: String?
    private var ready = false
    private var starting = false
    private var closed = false
    private var busy = false
    private let network: URLSession

    public init(config: MCPServerConfig, timeout: Duration = .seconds(30), launchEnvironment: [String: String]? = nil, responseLimit: Int = 1_048_576) {
        self.config = config; self.timeout = timeout
        self.launchEnvironment = launchEnvironment
        self.responseLimit = min(max(responseLimit, 1_048_576), 16_777_216)
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 30; settings.timeoutIntervalForResource = 35
        settings.httpShouldSetCookies = false; settings.urlCache = nil
        self.network = URLSession(configuration: settings, delegate: MCPRedirectPolicy(), delegateQueue: nil)
    }

    public func close() {
        closed = true; ready = false
        output?.readabilityHandler = nil; errorOutput?.readabilityHandler = nil
        reader?.cancel(); reader = nil
        try? input?.close(); try? output?.close(); try? errorOutput?.close()
        input = nil; output = nil; errorOutput = nil
        if let process, process.isRunning {
            let pid = process.processIdentifier
            if pid > 0, pid != getpid() { kill(pid, SIGTERM) }
            // Kill only our own child if it ignores SIGTERM; do not orphan it.
            Task.detached {
                try? await Task.sleep(for: .seconds(1))
                if process.isRunning, pid > 0, pid != getpid() { kill(pid, SIGKILL) }
            }
        }
        process = nil; buffer.removeAll(); scanned = 0
        for timer in timers.values { timer.cancel() }; timers.removeAll()
        let outstanding = pending.values; pending.removeAll()
        for continuation in outstanding { continuation.resume(throwing: CancellationError()) }
        network.invalidateAndCancel()
    }

    public func listTools() async throws -> [MCPToolInfo] {
        try await start()
        var tools: [MCPToolInfo] = []; var cursor: String?; var cursors: Set<String> = []; var pages = 0
        repeat {
            pages += 1
            guard pages <= 30 else { throw ChatError.invalidRequest("MCP catalog exceeds 30 pages.") }
            let result = try await request("tools/list", params: cursor.map { ["cursor": .string($0)] } ?? [:])
            guard let entries = result["tools"]?.array else { throw ChatError.invalidRequest("MCP tools/list did not return a tool catalog.") }
            for entry in entries {
                guard let name = entry["name"]?.string, !name.isEmpty, let schema = entry["inputSchema"], schema.object != nil else { throw ChatError.invalidRequest("MCP tool is missing its name or input schema.") }
                tools.append(MCPToolInfo(name: name, description: String((entry["description"]?.string ?? "").prefix(2000)), schema: schema))
            }
            guard tools.count <= 500 else { throw ChatError.invalidRequest("MCP catalog exceeds 500 tools.") }
            guard Set(tools.map(\.name)).count == tools.count else { throw ChatError.invalidRequest("MCP catalog contains duplicate tool names.") }
            cursor = result["nextCursor"]?.string
            if let cursor, !cursors.insert(cursor).inserted { throw ChatError.invalidRequest("MCP server repeated its pagination cursor.") }
        } while cursor != nil
        return tools
    }

    public func callTool(name: String, arguments: JSONValue) async throws -> JSONValue {
        try await start()
        guard arguments.object != nil else { throw ChatError.invalidRequest("MCP tool arguments must be a JSON object.") }
        return try await request("tools/call", params: ["name": .string(name), "arguments": arguments])
    }

    private func start() async throws {
        try Task.checkCancellation()
        guard !closed else { throw ChatError.invalidRequest("MCP connection is closed. Test or reconnect this server.") }
        if ready { return }
        guard !starting else { throw ChatError.invalidRequest("MCP server is still connecting. Try again once it is ready.") }
        starting = true
        defer { starting = false }
        do {
            try config.validate()
            if config.transport == .stdio { try launch() }
            if config.protocolVersion != "2026-07-28" {
                let result = try await request("initialize", params: ["protocolVersion": .string(config.protocolVersion),
                    "capabilities": .object([:]), "clientInfo": .object(["name": .string("Rick"), "version": .string("0.3.0")])])
                guard result["protocolVersion"]?.string == config.protocolVersion else {
                    throw ChatError.invalidRequest("MCP server negotiated a different protocol version. Select that version in its configuration.")
                }
                try await notification("notifications/initialized", params: [:])
            }
            ready = true
        } catch { close(); throw error }
    }

    private func launch() throws {
        let child = Process(); let stdin = Pipe(); let stdout = Pipe(); let stderr = Pipe()
        child.executableURL = config.command.hasPrefix("/") ? URL(fileURLWithPath: config.command) : URL(fileURLWithPath: "/usr/bin/env")
        child.arguments = (config.command.hasPrefix("/") ? [] : [config.command]) + config.args
        var environment = launchEnvironment ?? ProcessInfo.processInfo.environment
        environment["PATH"] = environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        for (key, value) in config.env { environment[key] = try Self.expand(value) }
        child.environment = environment
        child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
        input = stdin.fileHandleForWriting; output = stdout.fileHandleForReading; errorOutput = stderr.fileHandleForReading
        // A helper can exit between readiness and write(). Treat EPIPE as a transport error,
        // never as SIGPIPE terminating the entire app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let (chunks, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(responseLimit / 4096 + 32))
        reader = Task { [weak self] in
            for await data in chunks { await self?.receive(data) }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if case .dropped = continuation.yield(data) { continuation.finish() }
            if data.isEmpty { handle.readabilityHandler = nil; continuation.finish() }
        }
        // Drain stderr, but do not surface credentials from third-party logs.
        stderr.fileHandleForReading.readabilityHandler = { handle in if handle.availableData.isEmpty { handle.readabilityHandler = nil } }
        child.terminationHandler = { [weak self] _ in Task { await self?.childExited() } }
        do { try child.run(); process = child }
        catch { throw ChatError.invalidRequest("Could not launch MCP command. Use an absolute executable path and verify it is installed. \(error.localizedDescription)") }
    }

    private func childExited() {
        guard !closed else { return }
        let outstanding = pending.values; pending.removeAll()
        for timer in timers.values { timer.cancel() }; timers.removeAll()
        for continuation in outstanding { continuation.resume(throwing: ChatError.invalidRequest("MCP server exited before returning a response.")) }
        close()
    }

    private func receive(_ data: Data) {
        guard !closed else { return }
        guard !data.isEmpty else { childExited(); return }
        buffer.append(data)
        guard buffer.count <= responseLimit else { failAll("MCP output exceeded its response limit."); return }
        while let newline = buffer[scanned...].firstIndex(of: 10) {
            let line = Data(buffer[..<newline]); buffer.removeSubrange(...newline); scanned = 0
            if line.isEmpty { continue }
            do {
                let message = try JSONDecoder().decode(JSONValue.self, from: line)
                if message["method"] != nil {
                    // Legacy servers may request optional client features. None
                    // are advertised, so reject them explicitly rather than hang.
                    if let id = message["id"] {
                        try send(.object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32601), "message": .string("Client capability not supported")])]))
                    }
                    continue
                }
                guard let id = message["id"]?.string else { continue }
                guard let continuation = pending.removeValue(forKey: id) else { continue }
                timers.removeValue(forKey: id)?.cancel()
                do { continuation.resume(returning: try MCPWire.response(message, id: id) ?? .null) }
                catch { continuation.resume(throwing: error) }
            } catch { failAll("MCP stdout contained invalid JSON-RPC. Server logging must use stderr."); return }
        }
        scanned = buffer.count
    }

    private func failAll(_ message: String) {
        let outstanding = pending.values; pending.removeAll()
        for continuation in outstanding { continuation.resume(throwing: ChatError.invalidRequest(message)) }
        close()
    }

    private func send(_ value: JSONValue) throws {
        guard let input else { throw ChatError.invalidRequest("MCP process is not connected.") }
        var data = try JSONEncoder().encode(value); data.append(10)
        guard data.count <= 32768 else { throw ChatError.invalidRequest("MCP request exceeds 32 KB.") }
        try input.write(contentsOf: data)
    }

    private func parameters(_ original: [String: JSONValue]) -> [String: JSONValue] {
        guard config.protocolVersion == "2026-07-28" else { return original }
        var result = original
        result["_meta"] = .object(["io.modelcontextprotocol/protocolVersion": .string(config.protocolVersion),
            "io.modelcontextprotocol/clientCapabilities": .object([:]),
            "io.modelcontextprotocol/clientInfo": .object(["name": .string("Rick"), "version": .string("0.3.0")])])
        return result
    }

    private func request(_ method: String, params: [String: JSONValue]) async throws -> JSONValue {
        try Task.checkCancellation()
        guard !closed, !busy else { throw ChatError.invalidRequest("MCP connection is closed or busy.") }
        busy = true; defer { busy = false }
        let id = UUID().uuidString
        let message = JSONValue.object(["jsonrpc": .string("2.0"), "id": .string(id), "method": .string(method), "params": .object(parameters(params))])
        if config.transport == .http { return try await http(message, id: id, method: method) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                do { try send(message) }
                catch { pending.removeValue(forKey: id)?.resume(throwing: error); return }
                timers[id] = Task { [weak self, timeout] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.cancel(id: id, timedOut: true)
                }
            }
        } onCancel: { Task { await self.cancel(id: id, timedOut: false) } }
    }

    private func cancel(id: String, timedOut: Bool) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        timers.removeValue(forKey: id)?.cancel()
        try? send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"), "params": .object(["requestId": .string(id)])]))
        continuation.resume(throwing: timedOut ? ChatError.invalidRequest("MCP request timed out. It may have partially completed; verify in the service before retrying.") : CancellationError())
        close()
    }

    private func notification(_ method: String, params: [String: JSONValue]) async throws {
        let message = JSONValue.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params)])
        if config.transport == .stdio { try send(message) }
        else { _ = try await http(message, id: nil, method: method) }
    }

    private func http(_ message: JSONValue, id: String?, method: String) async throws -> JSONValue {
        guard let url = URL(string: config.url) else { throw ChatError.invalidRequest("Invalid MCP URL.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.httpBody = try JSONEncoder().encode(message)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(config.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        if config.protocolVersion == "2026-07-28" {
            request.setValue(method, forHTTPHeaderField: "Mcp-Method")
            if let name = message["params"]?["name"]?.string { request.setValue(name, forHTTPHeaderField: "Mcp-Name") }
        } else if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        for (name, value) in config.headers {
            let expanded = try Self.expand(value)
            guard !expanded.contains("\r"), !expanded.contains("\n") else { throw ChatError.invalidRequest("An MCP header value contains a newline.") }
            request.setValue(expanded, forHTTPHeaderField: name)
        }
        let (bytes, response) = try await network.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw ChatError.invalidRequest("MCP returned an invalid HTTP response.") }
        guard (200..<300).contains(response.statusCode) else {
            throw ChatError.invalidRequest("MCP HTTP \(response.statusCode). Check its URL, authentication headers, and protocol version. OAuth sign-in is not implemented.")
        }
        if config.protocolVersion != "2026-07-28", let session = response.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = session }
        guard let id else { return .null }
        let sse = response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
        var body = Data(); var line = Data(); var eventData: [String] = []; var total = 0
        for try await byte in bytes {
            try Task.checkCancellation()
            total += 1
            guard total <= 1_048_576 else { throw ChatError.invalidRequest("MCP response exceeds 1 MB.") }
            if !sse { body.append(byte); continue }
            if byte == 10 {
                let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines)
                line.removeAll(keepingCapacity: true)
                if text.isEmpty {
                    if !eventData.isEmpty {
                        let value = try JSONDecoder().decode(JSONValue.self, from: Data(eventData.joined(separator: "\n").utf8))
                        if let result = try MCPWire.response(value, id: id) { return result }
                        eventData.removeAll()
                    }
                } else if text.hasPrefix("data:") { eventData.append(String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
            } else { line.append(byte) }
        }
        if sse, !eventData.isEmpty { body = Data(eventData.joined(separator: "\n").utf8) }
        guard !body.isEmpty, let result = try MCPWire.response(JSONDecoder().decode(JSONValue.self, from: body), id: id) else {
            throw ChatError.invalidRequest("MCP response ended without a matching result. Do not automatically replay a tool call.")
        }
        return result
    }

    private static let reference = NSRegularExpression.constant(#"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#)

    static func expand(_ value: String) throws -> String {
        var output = value
        for match in reference.matches(in: value, range: NSRange(value.startIndex..., in: value)).reversed() {
            guard let full = Range(match.range, in: value), let name = Range(match.range(at: 1), in: value),
                  let replacement = ProcessInfo.processInfo.environment[String(value[name])] else {
                throw ChatError.invalidRequest("An MCP environment reference is not set in Rick's launch environment.")
            }
            output.replaceSubrange(full, with: replacement)
        }
        return output
    }
}
