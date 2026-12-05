import Foundation
import RChat
import RCore
import RHome
import Darwin
import os

private final class MCPRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Auth headers and local-service requests must not silently change origin.
        guard let old = response.url, let new = request.url,
              old.scheme == new.scheme, old.host == new.host, old.port == new.port else { completionHandler(nil); return }
        completionHandler(request)
    }
}

/// The live stdio server groups of one owner, so a quit can kill them all without waiting on any connection.
final class MCPGroups: Sendable {
    private let pids = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    func add(_ pid: pid_t) { pids.withLock { _ = $0.insert(pid) } }
    func remove(_ pid: pid_t) { pids.withLock { _ = $0.remove(pid) } }
    func killAll() { pids.withLock { groups in groups.forEach { killpg($0, SIGKILL) }; groups.removeAll() } }
}

/// A stdio server leading its own process group, so killpg also reaches what npx, uvx, node and python start.
private final class MCPChild: @unchecked Sendable {
    let pid: pid_t
    private let groups: MCPGroups
    private let reaped = OSAllocatedUnfairLock(initialState: false)
    private var exitWatch: DispatchSourceProcess?

    private init(pid: pid_t, groups: MCPGroups) { self.pid = pid; self.groups = groups }

    static func spawn(executable: String, arguments: [String], environment: [String: String], groups: MCPGroups, onExit: @escaping @Sendable () -> Void) throws
        -> (child: MCPChild, input: FileHandle, output: FileHandle, error: FileHandle) {
        var toChild: [Int32] = [0, 0], fromChild: [Int32] = [0, 0], errors: [Int32] = [0, 0]
        guard pipe(&toChild) == 0, pipe(&fromChild) == 0, pipe(&errors) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
        // Own group so closing reaches grandchildren; default signals so nothing Rick ignores or blocks (SIGTERM, SIGPIPE) is inherited.
        var none = sigset_t(), every = sigset_t()
        sigemptyset(&none); sigfillset(&every)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &every)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(toChild[0]); close(fromChild[1]); close(errors[1])
        guard code == 0 else {
            close(toChild[1]); close(fromChild[0]); close(errors[0])
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let child = MCPChild(pid: pid, groups: groups)
        groups.add(pid)
        let watch = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        watch.setEventHandler { [weak child] in _ = child?.reap(); onExit() }
        child.exitWatch = watch
        watch.activate()
        return (child, FileHandle(fileDescriptor: toChild[1], closeOnDealloc: true),
                FileHandle(fileDescriptor: fromChild[0], closeOnDealloc: true), FileHandle(fileDescriptor: errors[0], closeOnDealloc: true))
    }

    /// True once the leader is reaped, so a pid is never waited on twice.
    private func reap() -> Bool {
        reaped.withLock { done in
            guard !done else { return true }
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result > 0 || (result < 0 && errno == ECHILD) { done = true }
            return done
        }
    }

    private func waitForLeader() {
        var polls = 0
        while !reap(), polls < 100 { usleep(10_000); polls += 1 }
    }

    /// Asks the group to end, gives the leader up to a second, then kills whatever is left. Synchronous so a quitting app cannot skip it.
    func stop() {
        killpg(pid, SIGTERM)
        waitForLeader()
        killpg(pid, SIGKILL)
        waitForLeader()
        exitWatch?.cancel(); exitWatch = nil
        groups.remove(pid)
    }
}

private struct MCPHTTPFailure: Error {
    let status: Int
    let authenticate: String?
}

public actor MCPConnection {
    /// Tool arguments are small; this bounds a runaway request before it reaches a server that reads one line at a time.
    private static let requestLimit = 32768
    private let config: MCPServerConfig
    private let oauth: MCPOAuth?
    private let timeout: Duration
    private let launchEnvironment: [String: String]?
    private let responseLimit: Int
    private let groups: MCPGroups
    private let elicit: MCPElicit?
    private var process: MCPChild?
    private var input: FileHandle?
    private var output: FileHandle?
    private var errorOutput: FileHandle?
    private var reader: Task<Void, Never>?
    private var buffer = Data()
    private var scanned = 0
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var sessionID: String?
    /// The protocol revision in use: the pinned one, else what negotiation settled on.
    private var version: String
    private var ready = false
    private var starting = false
    private var closed = false
    private var busy = false
    private let network: URLSession
    private static let newest = "2026-07-28"
    private static let negotiated = OSAllocatedUnfairLock(initialState: [String: String]())

    /// Names the server, so a connection rebuilt after a failure skips the probe that already answered.
    private static func negotiationKey(_ config: MCPServerConfig) -> String { "\(config.name)|\(config.url)|\(config.command)|\(config.args.joined(separator: " "))" }

    /// The version in use for a pinned server, or the one an unpinned server settled on, else "auto" before its first connection.
    public static func versionLabel(_ config: MCPServerConfig) -> String {
        (config.pinsProtocol ? config.protocolVersion : negotiated.withLock { $0[negotiationKey(config)] }) ?? "auto"
    }

    public init(config: MCPServerConfig, timeout: Duration = .seconds(30), launchEnvironment: [String: String]? = nil, responseLimit: Int = 1_048_576) {
        self.init(config: config, timeout: timeout, launchEnvironment: launchEnvironment, responseLimit: responseLimit, groups: MCPGroups(), oauth: nil)
    }

    init(config: MCPServerConfig, timeout: Duration = .seconds(30), launchEnvironment: [String: String]? = nil, responseLimit: Int = 1_048_576, groups: MCPGroups, oauth: MCPOAuth?, elicit: MCPElicit? = nil) {
        // A header the person set by hand wins: Rick signs in only when none of its own making is there.
        let signsIn = config.transport == .http && !config.headers.keys.contains { $0.lowercased() == "authorization" }
        self.oauth = signsIn ? (oauth ?? MCPOAuth(server: config)) : nil
        self.groups = groups; self.config = config; self.timeout = timeout; self.elicit = elicit
        version = config.pinsProtocol ? config.protocolVersion : Self.negotiated.withLock { $0[Self.negotiationKey(config)] } ?? Self.newest
        self.launchEnvironment = launchEnvironment
        self.responseLimit = min(max(responseLimit, 1_048_576), 16_777_216)
        let settings = URLSessionConfiguration.ephemeral
        let seconds = max(Double(timeout.components.seconds), 1)
        settings.timeoutIntervalForRequest = seconds; settings.timeoutIntervalForResource = seconds + 5
        settings.httpShouldSetCookies = false; settings.urlCache = nil
        self.network = URLSession(configuration: settings, delegate: MCPRedirectPolicy(), delegateQueue: nil)
    }

    public func close() {
        closed = true; ready = false
        output?.readabilityHandler = nil; errorOutput?.readabilityHandler = nil
        reader?.cancel(); reader = nil
        try? input?.close(); try? output?.close(); try? errorOutput?.close()
        input = nil; output = nil; errorOutput = nil
        process?.stop(); process = nil; buffer.removeAll(); scanned = 0
        for timer in timers.values { timer.cancel() }; timers.removeAll()
        let outstanding = pending.values; pending.removeAll()
        for continuation in outstanding { continuation.resume(throwing: CancellationError()) }
        network.invalidateAndCancel()
    }

    /// What the server said about itself in `initialize`, once the connection is ready.
    public private(set) var instructions: String?

    /// Names (or positions, for an entry with no name) the last `listTools` dropped because the entry had no input schema or repeated a name.
    public private(set) var skippedTools: [String] = []

    /// One bad entry does not hide the rest of the catalog. O(tools) over all pages.
    public func listTools() async throws -> [MCPToolInfo] {
        try await start()
        var tools: [MCPToolInfo] = []; var names: Set<String> = []; var skipped: [String] = []
        var cursor: String?; var cursors: Set<String> = []; var pages = 0
        repeat {
            pages += 1
            guard pages <= 30 else { throw ChatError.invalidRequest("MCP catalog exceeds 30 pages.") }
            let result = try await request("tools/list", params: cursor.map { ["cursor": .string($0)] } ?? [:])
            guard let entries = result["tools"]?.array else { throw ChatError.invalidRequest("MCP tools/list did not return a tool catalog.") }
            for entry in entries {
                guard let name = entry["name"]?.string, !name.isEmpty, let schema = entry["inputSchema"], schema.object != nil, names.insert(name).inserted else {
                    let label = entry["name"]?.string ?? ""
                    skipped.append(label.isEmpty ? "#\(tools.count + skipped.count + 1)" : label); continue
                }
                tools.append(MCPToolInfo(name: name, description: String((entry["description"]?.string ?? "").prefix(2000)), schema: schema, hints: MCPHints(entry["annotations"])))
            }
            guard tools.count <= 500 else { throw ChatError.invalidRequest("MCP catalog exceeds 500 tools.") }
            cursor = result["nextCursor"]?.string
            if let cursor, !cursors.insert(cursor).inserted { throw ChatError.invalidRequest("MCP server repeated its pagination cursor.") }
        } while cursor != nil
        skippedTools = skipped
        return tools
    }

    public func callTool(name: String, arguments: JSONValue) async throws -> JSONValue {
        try await start()
        guard arguments.object != nil else { throw ChatError.invalidRequest("MCP tool arguments must be a JSON object.") }
        var params: [String: JSONValue] = ["name": .string(name), "arguments": arguments]
        for _ in 0..<5 {
            let result = try await request("tools/call", params: params)
            guard result["resultType"]?.string == "input_required" else { return result }
            params["inputResponses"] = .object(try await inputResponses(to: result["inputRequests"]?.object ?? [:]))
            params["requestState"] = result["requestState"]
        }
        throw ChatError.invalidRequest("This MCP server kept asking for more input. Try the call again.")
    }

    /// The 2026-07-28 way for a server to ask the person something: the call returns what it needs and Rick retries it with the answers.
    private func inputResponses(to requests: [String: JSONValue]) async throws -> [String: JSONValue] {
        guard requests.count <= 8 else { throw ChatError.invalidRequest("This MCP server asked for too much input at once.") }
        var answers: [String: JSONValue] = [:]
        for (key, entry) in requests.sorted(by: { $0.key < $1.key }) {
            guard entry["method"]?.string == "elicitation/create" else { throw ChatError.invalidRequest("This MCP server asked for a capability Rick does not offer.") }
            answers[key] = try await elicitation(entry["params"] ?? .null)
        }
        return answers
    }

    /// The `ElicitResult` for one request. A request Rick cannot show, or an answer that does not fit the schema, is declined, never sent.
    private func elicitation(_ params: JSONValue) async throws -> JSONValue {
        guard let elicit, !asking, let request = try? MCPElicitation(server: config.name, account: config.account, params: params) else { return .object(["action": .string("decline")]) }
        asking = true; pauseTimers()
        defer { asking = false; rearmTimers() }
        switch await elicit(request) {
        case .accept(let content):
            guard let checked = request.checked(content) else { return .object(["action": .string("decline")]) }
            return .object(["action": .string("accept"), "content": .object(checked)])
        case .decline: return .object(["action": .string("decline")])
        case .cancel: return .object(["action": .string("cancel")])
        }
    }

    /// One form at a time per server: a request that arrives while one is open is declined, so a server cannot stack forms.
    private var asking = false

    /// A person typing is not a stalled server, so no request times out while a form is open.
    private func pauseTimers() { for timer in timers.values { timer.cancel() }; timers.removeAll() }
    private func rearmTimers() { for id in pending.keys { arm(id) } }
    private func arm(_ id: String) {
        timers[id] = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.cancel(id: id, timedOut: true)
        }
    }

    private func start() async throws {
        try Task.checkCancellation()
        guard !closed else { throw ChatError.invalidRequest("MCP connection is closed. Test or reconnect this server.") }
        if ready { return }
        guard !starting else { throw ChatError.invalidRequest("MCP server is still connecting. Try again once it is ready.") }
        starting = true
        defer { starting = false }
        let span = Perf.begin(.mcpStart)
        defer { Perf.end(span, "server=\(config.name)") }
        do {
            try config.validate()
            if config.transport == .stdio { try launch() }
            try await negotiate()
            if !config.pinsProtocol { let settled = version; Self.negotiated.withLock { $0[Self.negotiationKey(config)] = settled } }
            ready = true
        } catch { close(); throw error }
    }

    /// A pinned version is used as written. Otherwise `server/discover` (2026-07-28) is tried first and a server that answers it with an error gets the initialize handshake, at whatever supported version it picks.
    private func negotiate() async throws {
        if version == Self.newest {
            if config.pinsProtocol { return }
            do {
                let found = try await request("server/discover", params: [:])
                if found["supportedVersions"]?.array?.contains(.string(Self.newest)) == true { instructions = found["instructions"]?.string; return }
            } catch is ChatError where !closed {}
            version = "2025-11-25"
        }
        let result = try await request("initialize", params: ["protocolVersion": .string(version),
            "capabilities": capabilities, "clientInfo": .object(["name": .string("Rick"), "version": .string("0.3.0")])])
        let answered = result["protocolVersion"]?.string
        if answered != version {
            guard !config.pinsProtocol, let answered, MCPServerConfig.supportedVersions.contains(answered) else {
                throw ChatError.invalidRequest("MCP server negotiated a different protocol version. Select that version in its configuration.")
            }
            version = answered
        }
        instructions = result["instructions"]?.string
        try await notification("notifications/initialized", params: [:])
    }

    private func launch() throws {
        let absolute = config.command.hasPrefix("/")
        var environment = launchEnvironment ?? ProcessInfo.processInfo.environment
        environment["PATH"] = launchEnvironment == nil ? LoginShellPath.value : environment["PATH"] ?? LoginShellPath.value
        for (key, value) in config.env { environment[key] = try Self.expand(value) }
        if !Self.exists(config.command, path: environment["PATH"] ?? "") { throw ChatError.invalidRequest(Self.notFound(config.command)) }
        let spawned: (child: MCPChild, input: FileHandle, output: FileHandle, error: FileHandle)
        do {
            spawned = try MCPChild.spawn(executable: absolute ? config.command : "/usr/bin/env", arguments: (absolute ? [] : [config.command]) + config.args,
                                         environment: environment, groups: groups) { [weak self] in Task { await self?.childExited() } }
        } catch { throw ChatError.invalidRequest("Could not launch MCP command. Use an absolute executable path and verify it is installed. \(error.localizedDescription)") }
        process = spawned.child; input = spawned.input; output = spawned.output; errorOutput = spawned.error
        // A helper can exit between readiness and write(). Treat EPIPE as a transport error,
        // never as SIGPIPE terminating the entire app.
        _ = fcntl(spawned.input.fileDescriptor, F_SETNOSIGPIPE, 1)
        let (chunks, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(responseLimit / 4096 + 32))
        reader = Task { [weak self] in
            for await data in chunks { await self?.receive(data) }
        }
        spawned.output.readabilityHandler = { handle in
            let data = handle.availableData
            if case .dropped = continuation.yield(data) { continuation.finish() }
            if data.isEmpty { handle.readabilityHandler = nil; continuation.finish() }
        }
        // Drain stderr, but do not surface credentials from third-party logs.
        spawned.error.readabilityHandler = { handle in if handle.availableData.isEmpty { handle.readabilityHandler = nil } }
    }

    private static let installHints = ["npx": "Install Node.js from nodejs.org", "node": "Install Node.js from nodejs.org", "npm": "Install Node.js from nodejs.org",
        "uvx": "Install uv from docs.astral.sh/uv", "uv": "Install uv from docs.astral.sh/uv", "python3": "Install Python from python.org",
        "docker": "Install Docker Desktop or OrbStack"]

    /// `env` reports a missing command only as the server exiting, so the lookup happens here. O(PATH entries).
    private static func exists(_ command: String, path: String) -> Bool {
        let files = FileManager.default
        return command.contains("/") ? files.isExecutableFile(atPath: command) : path.split(separator: ":").contains { files.isExecutableFile(atPath: "\($0)/\(command)") }
    }

    static func notFound(_ command: String) -> String {
        let name = (command as NSString).lastPathComponent
        return "\(name) not found. \(installHints[name] ?? "Install it or use an absolute executable path in this server's command")."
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
                    if message["method"]?.string == "elicitation/create", elicit != nil, version != Self.newest, let id = message["id"] {
                        let params = message["params"] ?? .null
                        Task { await self.answerElicitation(id: id, params: params) }
                        continue
                    }
                    // Any other request is for a feature Rick does not advertise, so reject it explicitly rather than hang.
                    if let id = message["id"] {
                        try send(.object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32601), "message": .string("Client capability not supported")])]))
                    }
                    continue
                }
                guard let id = message["id"]?.string else { continue }
                guard let continuation = pending.removeValue(forKey: id) else { continue }
                timers.removeValue(forKey: id)?.cancel()
                do { continuation.resume(returning: try MCPWire.response(message, id: id, inputAllowed: acceptsInput) ?? .null) }
                catch { continuation.resume(throwing: error) }
            } catch { failAll("MCP stdout contained invalid JSON-RPC. Server logging must use stderr."); return }
        }
        scanned = buffer.count
    }

    private func answerElicitation(id: JSONValue, params: JSONValue) async {
        let result = (try? await elicitation(params)) ?? .object(["action": .string("cancel")])
        try? send(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
    }

    private func failAll(_ message: String) {
        let outstanding = pending.values; pending.removeAll()
        for continuation in outstanding { continuation.resume(throwing: ChatError.invalidRequest(message)) }
        close()
    }

    private func send(_ value: JSONValue) throws {
        guard let input else { throw ChatError.invalidRequest("MCP process is not connected.") }
        var data = try JSONEncoder().encode(value); data.append(10)
        guard data.count <= Self.requestLimit else { throw ChatError.invalidRequest("MCP request exceeds 32 KB.") }
        try input.write(contentsOf: data)
    }

    private var acceptsInput: Bool { elicit != nil && version == Self.newest }
    private var capabilities: JSONValue { elicit == nil ? .object([:]) : .object(["elicitation": .object(["form": .object([:])])]) }

    private func parameters(_ original: [String: JSONValue]) -> [String: JSONValue] {
        guard version == Self.newest else { return original }
        var result = original
        result["_meta"] = .object(["io.modelcontextprotocol/protocolVersion": .string(version),
            "io.modelcontextprotocol/clientCapabilities": capabilities,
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
                arm(id)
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

    private static let transient: Set<Int> = [429, 502, 503, 504]

    /// Signs in on a 401 or `insufficient_scope`, re-initializes after an expired legacy session, and backs off on a flaky link,
    /// each at most once or twice. A tool call is never replayed after a failure that might have reached the server.
    private func http(_ message: JSONValue, id: String?, method: String) async throws -> JSONValue {
        var token = try await oauth?.token()
        var signedIn = false, reinitialized = false, retries = 0
        while true {
            do { return try await httpOnce(message, id: id, method: method, token: token) }
            catch let failure as MCPHTTPFailure {
                let challenge = MCPChallenge(header: failure.authenticate)
                if let oauth, !signedIn, failure.status == 401 || (failure.status == 403 && challenge.error == "insufficient_scope") {
                    signedIn = true
                    if failure.status == 401, let renewed = try await oauth.renew(rejected: token, challenge: challenge) { token = renewed }
                    else { token = try await oauth.authorize(challenge) }
                    continue
                }
                if failure.status == 404, sessionID != nil, !reinitialized, method != "initialize" {
                    reinitialized = true; sessionID = nil
                    try await reinitialize()
                    continue
                }
                let rejectedBeforeWork = failure.status == 429 || failure.status == 503
                if Self.transient.contains(failure.status), retries < 2, rejectedBeforeWork || method != "tools/call" {
                    try await Task.sleep(for: .milliseconds(500 << retries)); retries += 1
                    continue
                }
                throw ChatError.invalidRequest("MCP HTTP \(failure.status). Check its URL, authentication headers, and protocol version.")
            } catch let error as URLError where method != "tools/call" && retries < 2 && error.code != .cancelled {
                try await Task.sleep(for: .milliseconds(500 << retries)); retries += 1
            }
        }
    }

    private func reinitialize() async throws {
        let id = UUID().uuidString
        let result = try await http(.object(["jsonrpc": .string("2.0"), "id": .string(id), "method": .string("initialize"), "params": .object([
            "protocolVersion": .string(version), "capabilities": capabilities,
            "clientInfo": .object(["name": .string("Rick"), "version": .string("0.3.0")])])]), id: id, method: "initialize")
        guard result["protocolVersion"]?.string == version else { throw ChatError.invalidRequest("MCP server negotiated a different protocol version.") }
        try await notification("notifications/initialized", params: [:])
    }

    private func httpOnce(_ message: JSONValue, id: String?, method: String, token: String?) async throws -> JSONValue {
        guard let url = URL(string: config.url) else { throw ChatError.invalidRequest("Invalid MCP URL.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.httpBody = try JSONEncoder().encode(message)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        if version == Self.newest {
            request.setValue(method, forHTTPHeaderField: "Mcp-Method")
            if let name = message["params"]?["name"]?.string { request.setValue(name, forHTTPHeaderField: "Mcp-Name") }
        } else if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in config.headers {
            let expanded = try Self.expand(value)
            guard !expanded.contains("\r"), !expanded.contains("\n") else { throw ChatError.invalidRequest("An MCP header value contains a newline.") }
            request.setValue(expanded, forHTTPHeaderField: name)
        }
        let (bytes, response) = try await network.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw ChatError.invalidRequest("MCP returned an invalid HTTP response.") }
        guard (200..<300).contains(response.statusCode) else {
            throw MCPHTTPFailure(status: response.statusCode, authenticate: response.value(forHTTPHeaderField: "WWW-Authenticate"))
        }
        if version != Self.newest, let session = response.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = session }
        guard let id else { return .null }
        let sse = response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
        var body = Data(); var line = Data(); var eventData: [String] = []; var total = 0
        for try await byte in bytes {
            try Task.checkCancellation()
            total += 1
            guard total <= responseLimit else { throw ChatError.invalidRequest("MCP response exceeds \(responseLimit / 1_048_576) MB.") }
            if !sse { body.append(byte); continue }
            if byte == 10 {
                let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines)
                line.removeAll(keepingCapacity: true)
                if text.isEmpty {
                    if !eventData.isEmpty {
                        let value = try JSONDecoder().decode(JSONValue.self, from: Data(eventData.joined(separator: "\n").utf8))
                        if let result = try MCPWire.response(value, id: id, inputAllowed: acceptsInput) { return result }
                        eventData.removeAll()
                    }
                } else if text.hasPrefix("data:") { eventData.append(String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
            } else { line.append(byte) }
        }
        if sse, !eventData.isEmpty { body = Data(eventData.joined(separator: "\n").utf8) }
        guard !body.isEmpty, let result = try MCPWire.response(JSONDecoder().decode(JSONValue.self, from: body), id: id, inputAllowed: acceptsInput) else {
            throw ChatError.invalidRequest("MCP response ended without a matching result. Do not automatically replay a tool call.")
        }
        return result
    }

    private static let reference = NSRegularExpression.constant(#"\$\{(?:keychain:([A-Za-z0-9_.-]{1,64})|([A-Za-z_][A-Za-z0-9_]*))\}"#)

    /// Fills `${ENV_VAR}` from Rick's launch environment and `${keychain:NAME}` from the Keychain. A value that is only `keychain:NAME` is the same as `${keychain:NAME}`.
    static func expand(_ value: String, secrets: Keychain = MCPSecrets.keychain) throws -> String {
        let value = value.hasPrefix("keychain:") && !value.contains("${") ? "${\(value)}" : value
        var output = value
        for match in reference.matches(in: value, range: NSRange(value.startIndex..., in: value)).reversed() {
            guard let full = Range(match.range, in: value) else { continue }
            let replacement: String?
            if let name = Range(match.range(at: 1), in: value) { replacement = try? secrets.read(MCPSecrets.account(String(value[name]))) }
            else if let name = Range(match.range(at: 2), in: value) { replacement = ProcessInfo.processInfo.environment[String(value[name])] }
            else { replacement = nil }
            guard let replacement else { throw ChatError.invalidRequest("An MCP environment or keychain reference is not set. Set it in Rick's launch environment or in Settings > MCP.") }
            output.replaceSubrange(full, with: replacement)
        }
        return output
    }
}

/// Named secrets that `headers` and `env` in mcp.json point at with `keychain:NAME`.
public enum MCPSecrets {
    static let keychain = MCPOAuth.keychain
    static func account(_ name: String) -> String { "secret:" + name }
    private static let credentialName = NSRegularExpression.constant(#"(?i)authorization|secret|token|api[_-]?key|passw|credential"#)

    private static func valid(_ name: String) -> Bool { name.range(of: "^[A-Za-z0-9_.-]{1,64}$", options: .regularExpression) != nil }

    public static func set(_ value: String, named name: String) throws {
        guard valid(name), !value.isEmpty else {
            throw ChatError.invalidRequest("Secret names use 1-64 letters, numbers, dots, underscores or hyphens, and the value cannot be empty.")
        }
        try keychain.save(value, for: account(name))
    }

    private static func isLiteralSecret(_ key: String, _ value: String) -> Bool {
        !value.isEmpty && !value.contains("${") && !value.hasPrefix("keychain:") && (credentialName.hasMatch(in: key) || SecretGuard.looksSecret(value))
    }

    private static func fields(_ server: MCPServerConfig) -> [String: String] { server.transport == .http ? server.headers : server.env }

    /// `server.KEY` for every header or env value that holds a plaintext credential.
    public static func literals(in servers: [MCPServerConfig]) -> [String] {
        servers.flatMap { server in fields(server).filter { isLiteralSecret($0.key, $0.value) }.map { "\(server.name).\($0.key)" } }.sorted()
    }

    /// Saves each plaintext credential to the Keychain and returns the servers with `keychain:NAME` in its place. Every name is checked before anything is saved,
    /// and a save that fails puts back what the earlier ones replaced, so a failed import leaves the Keychain as it was.
    public static func migrate(_ servers: [MCPServerConfig]) throws -> [MCPServerConfig] {
        let moves: [(index: Int, key: String, value: String, name: String)] = servers.indices.flatMap { index in fields(servers[index]).filter { isLiteralSecret($0.key, $0.value) }.map { (index: index, key: $0.key, value: $0.value, name: "\(servers[index].name).\($0.key)") } }
        if let bad = moves.first(where: { !valid($0.name) }) {
            throw ChatError.invalidRequest("The \(bad.key) credential of the MCP server \(servers[bad.index].name) cannot move to the Keychain: the server name, a dot and the key must fit in 64 letters, numbers, dots, underscores or hyphens. Rename the server and add it again.")
        }
        var replaced: [(name: String, old: String?)] = []
        do {
            for move in moves {
                let old = try keychain.read(account(move.name))
                replaced.append((move.name, old))
                try set(move.value, named: move.name)
            }
        } catch {
            for (name, old) in replaced.reversed() { if let old { try? keychain.save(old, for: account(name)) } else { try? keychain.delete(account(name)) } }
            throw error
        }
        var next = servers
        for move in moves {
            if next[move.index].transport == .http { next[move.index].headers[move.key] = "keychain:" + move.name } else { next[move.index].env[move.key] = "keychain:" + move.name }
        }
        return next
    }
}
