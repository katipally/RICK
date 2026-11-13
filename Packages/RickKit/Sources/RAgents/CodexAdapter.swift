import Foundation
import os
import RChat

/// Drives `codex app-server` over JSON-RPC lines. Rick sends `on-request` approvals and a workspace-write sandbox on the thread and on every turn,
/// reads both back from Codex, and stops if they differ. Approvals reach Rick as server requests and wait for the gate.
public struct CodexAdapter: AgentAdapter {
    public let kind = AgentKind.codex
    private let locate: @Sendable () -> URL?
    private let ledger: AgentLedger?

    /// `locate` finds `codex`; tests replace it.
    public init(locate: @escaping @Sendable () -> URL? = { AgentLocator.find("codex") }, ledger: AgentLedger? = nil) { self.locate = locate; self.ledger = ledger }

    private var located: URL? { locate() }

    public func probe() async -> AgentProbe {
        guard let located else { return AgentProbe(installed: false, detail: AgentError.notInstalled(.codex).localizedDescription) }
        let version = await Self.query(located, ["--version"])?.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = await Self.loggedIn(located)
        return AgentProbe(installed: true, version: version, loggedIn: login, detail: login == false ? AgentError.notLoggedIn(.codex).localizedDescription : "\(located.path)" + (version.map { ", \($0)" } ?? ""))
    }

    private static func query(_ executable: URL, _ arguments: [String]) async -> (status: Int32, output: String)? {
        guard let command = try? AgentCommand(executable: executable, arguments: arguments, environment: AgentLocator.environment(for: executable), directory: FileManager.default.temporaryDirectory) else { return nil }
        return await AgentProcess.capture(command)
    }

    /// `codex login status` exits 0 and says "Logged in" when there is a login.
    private static func loggedIn(_ executable: URL) async -> Bool? {
        guard let result = await query(executable, ["login", "status"]) else { return nil }
        return result.status == 0 ? result.output.localizedCaseInsensitiveContains("logged in") : (result.output.localizedCaseInsensitiveContains("not logged in") ? false : nil)
    }

    static let arguments = ["app-server"]

    public func start(_ turn: AgentTurn) async throws -> any AgentSession {
        guard let located else { throw AgentError.notInstalled(.codex) }
        let command = try AgentCommand(executable: located, arguments: Self.arguments, environment: AgentLocator.environment(for: located), directory: turn.cwd)
        let session = CodexSession(process: try AgentProcess(command, ledger: ledger))
        do { try await withTaskCancellationHandler { try await session.begin(turn) } onCancel: { Task { await session.close() } } } catch { await session.close(); throw error }
        return session
    }
}

final class CodexSession: AgentSession {
    private struct State {
        var nextID = 1
        var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
        var answers: [String: JSONValue] = [:]
        var threadID: String?, turnID: String?
        var interrupted = false
        var ended: AgentEnd?
        var streamed: Set<String> = [], described: [String: String] = [:]
        var lastMessage = ""
    }
    private enum Failure: Error { case timedOut(String), exited }

    let updates: AsyncStream<AgentUpdate>
    private let process: AgentProcess
    private let sink: AsyncStream<AgentUpdate>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let pump = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(process: AgentProcess) {
        self.process = process
        (updates, sink) = AsyncStream<AgentUpdate>.makeStream(bufferingPolicy: .unbounded)
        let task = Task { [self] in
            for await line in process.lines {
                if process.overflowed { break }
                handle(line)
            }
            let status = await process.waitForExit()
            let (pending, ended, interrupted) = state.withLock { s in defer { s.pending = [:] }; return (s.pending, s.ended, s.interrupted) }
            pending.values.forEach { $0.resume(throwing: Failure.exited) }
            if ended != nil {}
            else if interrupted { sink.yield(.finished(.interrupted)) }
            else if process.overflowed { sink.yield(.finished(.failed("Codex wrote more than \(AgentProcess.maxTotal >> 20) MB of output, so Rick stopped it."))) }
            else { sink.yield(.finished(.failed("Codex exited (status \(status)) before it finished." + (process.stderrTail.isEmpty ? "" : " " + String(process.stderrTail.suffix(400)))))) }
            sink.finish()
        }
        pump.withLock { $0 = task }
    }

    // MARK: requests

    private func write(_ value: JSONValue) { process.send((try? JSONEncoder().encode(value)) ?? Data()) }

    private func request(_ method: String, _ params: JSONValue, timeout: Duration = .seconds(30)) async throws -> JSONValue {
        let id = state.withLock { s in defer { s.nextID += 1 }; return s.nextID }
        let timer = Task { [self] in
            try await Task.sleep(for: timeout)
            state.withLock { $0.pending.removeValue(forKey: id) }?.resume(throwing: Failure.timedOut(method))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            state.withLock { $0.pending[id] = continuation }
            write(.object(["id": .number(Double(id)), "method": .string(method), "params": params]))
        }
    }

    /// Handshake, login check, then a thread and a turn with the pinned approval and sandbox policy.
    func begin(_ turn: AgentTurn) async throws {
        do {
            _ = try await request("initialize", .object(["clientInfo": .object(["name": .string("rick"), "title": .string("Rick"), "version": .string("1")])]))
            write(.object(["method": .string("initialized"), "params": .object([:])]))
            let account = try await request("account/read", .object([:]))
            if account["requiresOpenaiAuth"]?.bool == true, account["account"] == nil || account["account"] == .null { throw AgentError.notLoggedIn(.codex) }
            var settings: [String: JSONValue] = ["cwd": .string(turn.cwd.path), "approvalPolicy": .string("on-request"), "sandbox": .string("workspace-write"), "approvalsReviewer": .string("user")]
            if let resume = turn.resume { settings["threadId"] = .string(resume) } else { settings["serviceName"] = .string("rick") }
            let thread = try await request(turn.resume == nil ? "thread/start" : "thread/resume", .object(settings))
            guard thread["approvalPolicy"]?.string == "on-request", thread.at("sandbox", "type")?.string == "workspaceWrite", thread["approvalsReviewer"]?.string == "user", let id = thread.at("thread", "id")?.string else {
                throw AgentError.refused("Codex did not apply the approval and sandbox settings Rick asked for, so Rick stopped it.")
            }
            state.withLock { $0.threadID = id }
            sink.yield(.session(id))
            let started = try await request("turn/start", .object(["threadId": .string(id), "input": .array([.object(["type": .string("text"), "text": .string(turn.prompt), "text_elements": .array([])])]),
                                                                   "approvalPolicy": .string("on-request"), "sandboxPolicy": .object(["type": .string("workspaceWrite")])]))
            state.withLock { $0.turnID = $0.turnID ?? started.at("turn", "id")?.string }
        } catch Failure.timedOut(let method) {
            throw AgentError.failedToStart("Codex did not answer \(method) in time.")
        } catch Failure.exited {
            throw AgentError.failedToStart("Codex exited while starting." + (process.stderrTail.isEmpty ? "" : " " + String(process.stderrTail.suffix(400))))
        }
    }

    // MARK: stream

    private static func describe(_ item: JSONValue) -> (name: String, argument: String, risk: Risk)? {
        switch item["type"]?.string {
        case "commandExecution": return ("shell", item["command"]?.string ?? "", .system)
        case "fileChange": return ("edit", (item["changes"]?.array ?? []).compactMap { $0["path"]?.string }.joined(separator: ", "), .system)
        case "mcpToolCall": return ("\(item["server"]?.string ?? "mcp").\(item["tool"]?.string ?? "tool")", String((item["arguments"]?.json ?? "").prefix(300)), .system)
        case "dynamicToolCall": return (item["tool"]?.string ?? "tool", String((item["arguments"]?.json ?? "").prefix(300)), .system)
        case "webSearch": return ("web", item["query"]?.string ?? "", .read)
        default: return nil
        }
    }

    private func handle(_ line: Data) {
        guard let message = JSONValue.parse(line) else { if !line.isEmpty { sink.yield(.notice("Skipped an unreadable line from Codex.")) }; return }
        let params = message["params"] ?? .null
        switch (message["id"], message["method"]?.string) {
        case (let id?, nil):
            let result: Result<JSONValue, Error> = message["error"] != nil ? .failure(AgentError.failedToStart(message.at("error", "message")?.string ?? "Codex refused the request.")) : .success(message["result"] ?? .null)
            if let id = id.int { state.withLock { $0.pending.removeValue(forKey: id) }?.resume(with: result) }
        case (let id?, let method?): serverRequest(id, method, params)
        case (nil, "item/started"?):
            guard let item = params["item"], let id = item["id"]?.string, let step = Self.describe(item) else { return }
            state.withLock { $0.described[id] = step.argument }
            sink.yield(.toolStarted(id: id, name: step.name, argument: step.argument, risk: step.risk))
        case (nil, "item/agentMessage/delta"?):
            guard let delta = params["delta"]?.string else { return }
            state.withLock { _ = $0.streamed.insert(params["itemId"]?.string ?? "") }
            sink.yield(.text(delta))
        case (nil, "item/completed"?):
            guard let item = params["item"], let id = item["id"]?.string else { return }
            if item["type"]?.string == "agentMessage" {
                let text = item["text"]?.string ?? ""
                let streamed = state.withLock { s in s.lastMessage = text; return s.streamed.contains(id) }
                if !streamed, !text.isEmpty { sink.yield(.text(text)) }
            } else if let step = Self.describe(item) {
                let status = item["status"]?.string ?? "completed"
                let output = item["aggregatedOutput"]?.string ?? ""
                sink.yield(.toolFinished(id: id, name: step.name, ok: status == "completed" && (item["exitCode"]?.int ?? 0) == 0, result: String((output.isEmpty ? status : output).suffix(2000))))
            }
        case (nil, "turn/started"?):
            state.withLock { $0.turnID = params.at("turn", "id")?.string ?? $0.turnID }
        case (nil, "error"?):
            sink.yield(.notice("Codex reported: " + (params.at("error", "message")?.string ?? "an error") + (params["willRetry"]?.bool == true ? " (retrying)" : "")))
        case (nil, "turn/completed"?):
            let turn = params["turn"]
            let end: AgentEnd = switch turn?["status"]?.string {
            case "completed": .completed(state.withLock { $0.lastMessage })
            case "interrupted": .interrupted
            default: .failed(turn?.at("error", "message")?.string ?? "Codex ended the turn with an error.")
            }
            guard state.withLock({ s in defer { s.ended = s.ended ?? end }; return s.ended == nil }) else { return }
            sink.yield(.finished(end))
            // The app-server outlives the turn; Rick is done with it.
            Task { [process] in await process.stop() }
        default: break
        }
    }

    private func serverRequest(_ id: JSONValue, _ method: String, _ params: JSONValue) {
        switch method {
        case "item/commandExecution/requestApproval":
            let command = params["command"]?.string ?? "a command"
            ask(id, tool: "shell", action: "agent", item: params["itemId"]?.string, summary: "Codex wants to run: \(command)" + (params["cwd"]?.string.map { "\nin \($0)" } ?? "") + (params["reason"]?.string.map { "\n\($0)" } ?? ""))
        case "item/fileChange/requestApproval":
            let files = params["itemId"]?.string.flatMap { id in state.withLock { $0.described[id] } } ?? ""
            ask(id, tool: "codex", action: "edit", item: params["itemId"]?.string, summary: "Codex wants to change files" + (files.isEmpty ? "" : ": \(files)") + (params["reason"]?.string.map { "\n\($0)" } ?? ""))
        default:
            write(.object(["id": id, "error": .object(["code": .number(-32601), "message": .string("Rick does not support \(method).")])]))
            sink.yield(.notice("Codex asked for \(method), which Rick does not support, so it was refused."))
        }
    }

    private func ask(_ id: JSONValue, tool: String, action: String, item: String?, summary: String) {
        let key = "r" + id.json
        state.withLock { $0.answers[key] = id }
        sink.yield(.approval(AgentApproval(id: key, tool: tool, action: action, summary: summary, toolID: item)))
    }

    // MARK: control

    func respond(_ approvalID: String, allow: Bool) async {
        guard let id = state.withLock({ $0.answers.removeValue(forKey: approvalID) }) else { return }
        write(.object(["id": id, "result": .object(["decision": .string(allow ? "accept" : "decline")])]))
    }

    func interrupt() async {
        let (thread, turn) = state.withLock { s in s.interrupted = true; return (s.threadID, s.turnID) }
        if let thread, let turn { Task { _ = try? await request("turn/interrupt", .object(["threadId": .string(thread), "turnId": .string(turn)])) } }
        Task { [process] in try? await Task.sleep(for: .seconds(5)); await process.stop() }
    }

    func close() async {
        await process.stop()
        await pump.withLock { $0 }?.value
    }
}
