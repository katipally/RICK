import Foundation
import os
import RChat
import RHome

public extension JSONValue {
    var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    var int: Int? { if case .number(let value) = self { Int(exactly: value) } else { nil } }
    func at(_ path: String...) -> JSONValue? { path.reduce(Optional(self)) { $0?[$1] } }
    static func parse(_ line: Data) -> JSONValue? { try? JSONDecoder().decode(JSONValue.self, from: line) }
}

extension AgentProcess {
    /// Runs a short CLI query and returns its exit status and combined stdout. Nil if it did not finish within `timeout`.
    static func capture(_ command: AgentCommand, timeout: Duration = .seconds(15)) async -> (status: Int32, output: String)? {
        guard let process = try? AgentProcess(command) else { return nil }
        process.closeInput()
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let watchdog = Task { try await Task.sleep(for: timeout); timedOut.withLock { $0 = true }; await process.stop(grace: .zero) }
        var output = ""
        await withTaskCancellationHandler {
            for await line in process.lines where output.count < 64 * 1024 { output += String(decoding: line, as: UTF8.self) + "\n" }
        } onCancel: { Task { await process.stop(grace: .zero) } }
        let status = await process.waitForExit()
        watchdog.cancel()
        return timedOut.withLock { $0 } ? nil : (status, output)
    }
}

/// Drives `claude -p` with stream-json output. Its permission asks go to `mcp__rick__approve`, which `rick mcp serve --approve-only` answers through the engine.
public struct ClaudeAdapter: AgentAdapter {
    public let kind = AgentKind.claude
    private let home: RickHome
    private let rick: URL?
    private let locate: @Sendable () -> URL?
    private let ledger: AgentLedger?

    /// `rick` is the command line tool the agent launches to reach the approval gate. `locate` finds `claude`; tests replace it.
    public init(home: RickHome, rick: URL?, locate: @escaping @Sendable () -> URL? = { AgentLocator.find("claude") }, ledger: AgentLedger? = nil) { self.home = home; self.rick = rick; self.locate = locate; self.ledger = ledger }

    private var located: URL? { locate() }

    public func probe() async -> AgentProbe {
        guard let located else { return AgentProbe(installed: false, detail: AgentError.notInstalled(.claude).localizedDescription) }
        let version = await Self.query(located, ["--version"])?.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = await Self.loggedIn(located)
        return AgentProbe(installed: true, version: version, loggedIn: login, detail: login == false ? AgentError.notLoggedIn(.claude).localizedDescription : "\(located.path)" + (version.map { ", \($0)" } ?? ""))
    }

    private static func query(_ executable: URL, _ arguments: [String]) async -> (status: Int32, output: String)? {
        guard let command = try? AgentCommand(executable: executable, arguments: arguments, environment: AgentLocator.environment(for: executable), directory: FileManager.default.temporaryDirectory) else { return nil }
        return await AgentProcess.capture(command)
    }

    private static func loggedIn(_ executable: URL) async -> Bool? {
        guard let output = await query(executable, ["auth", "status"])?.output, let json = JSONValue.parse(Data(output.utf8)) else { return nil }
        return json["loggedIn"]?.bool
    }

    /// Everything on the command line. The prompt is not here: it goes to stdin, so it can never be read as a flag.
    /// Only the user's own settings load: a repo's `.claude/settings*.json` could carry allow rules, hooks or a permission mode that skip Rick's approver.
    static func arguments(config: URL, session: String, resuming: Bool) -> [String] {
        ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--permission-mode", "default", "--permission-prompt-tool", "mcp__rick__approve",
         "--mcp-config", config.path, "--strict-mcp-config", "--setting-sources", "user", resuming ? "--resume" : "--session-id", session]
    }

    public func start(_ turn: AgentTurn) async throws -> any AgentSession {
        guard let located else { throw AgentError.notInstalled(.claude) }
        guard let rick else { throw AgentError.refused("Rick cannot find its own command line tool, so it cannot route Claude Code's approvals and will not start it.") }
        if let resume = turn.resume, UUID(uuidString: resume) == nil { throw AgentError.refused("That is not a Claude Code session id.") }
        if await Self.loggedIn(located) == false { throw AgentError.notLoggedIn(.claude) }
        let folder = home.run.appendingPathComponent("agents", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let config = folder.appendingPathComponent("\(turn.taskID.filter { $0.isLetter || $0.isNumber || $0 == "-" }).json")
        let server: JSONValue = .object(["type": .string("stdio"), "command": .string(rick.path), "args": .array(["mcp", "serve", "--approve-only"].map(JSONValue.string)),
                                         "env": .object(["RICK_HOME": .string(home.root.path), "RICK_AGENT": .string("claude"), "RICK_AGENT_TASK": .string(turn.taskID)])])
        guard FileManager.default.createFile(atPath: config.path, contents: try JSONEncoder().encode(JSONValue.object(["mcpServers": .object(["rick": server])])), attributes: [.posixPermissions: 0o600]) else {
            throw AgentError.failedToStart("Could not write the approval bridge settings. Check free disk space.")
        }
        do {
            let session = turn.resume ?? UUID().uuidString.lowercased()
            let command = try AgentCommand(executable: located, arguments: Self.arguments(config: config, session: session, resuming: turn.resume != nil), environment: AgentLocator.environment(for: located), directory: turn.cwd)
            let process = try AgentProcess(command, ledger: ledger)
            process.send(Data(turn.prompt.utf8))
            process.closeInput()
            return ClaudeSession(process: process, config: config)
        } catch {
            try? FileManager.default.removeItem(at: config)
            throw error
        }
    }
}

/// Turns Claude Code's stream-json lines into updates. Text comes from partial-message deltas; a whole assistant message supplies text only when no delta preceded it.
struct ClaudeParser {
    private var sawDelta = false
    private var names: [String: String] = [:]
    private(set) var sessionID: String?
    /// The CLI reported any mode but the one that asks. The caller must kill it now, not after the usual grace.
    private(set) var refused = false

    private static let reads: Set<String> = ["Read", "Glob", "Grep", "LS", "WebSearch", "WebFetch", "TodoWrite", "NotebookRead"]

    mutating func parse(_ line: Data) -> [AgentUpdate] {
        guard let message = JSONValue.parse(line), let type = message["type"]?.string else { return line.isEmpty ? [] : [.notice("Skipped an unreadable line from Claude Code.")] }
        let nested = message["parent_tool_use_id"]?.string != nil
        switch type {
        case "system":
            switch message["subtype"]?.string {
            case "init":
                sessionID = message["session_id"]?.string
                if let mode = message["permissionMode"]?.string, !["default", "manual"].contains(mode.lowercased()) { refused = true; return [.finished(.failed("Claude Code started in the \(mode) mode, which does not ask first, so Rick stopped it."))] }
                return sessionID.map { [.session($0)] } ?? []
            case "api_retry": return [.notice("Claude Code is retrying (attempt \(message["attempt"]?.int ?? 0)): \(message["error"]?.string ?? "error").")]
            default: return []
            }
        case "stream_event":
            guard !nested, message.at("event", "delta", "type")?.string == "text_delta", let text = message.at("event", "delta", "text")?.string else { return [] }
            sawDelta = true
            return [.text(text)]
        case "assistant":
            let blocks = message.at("message", "content")?.array ?? []
            defer { if !nested { sawDelta = false } }
            return blocks.compactMap { block in
                switch block["type"]?.string {
                case "text": return nested || sawDelta ? nil : block["text"]?.string.map(AgentUpdate.text)
                case "tool_use":
                    let name = block["name"]?.string ?? "tool", id = block["id"]?.string ?? name
                    names[id] = name
                    return .toolStarted(id: id, name: name, argument: Self.summary(block["input"]), risk: Self.reads.contains(name) ? .read : .system)
                default: return nil
                }
            }
        case "user":
            return (message.at("message", "content")?.array ?? []).compactMap { block in
                guard block["type"]?.string == "tool_result", let id = block["tool_use_id"]?.string else { return nil }
                let content = block["content"]
                let text = content?.string ?? (content?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
                return .toolFinished(id: id, name: names[id] ?? "tool", ok: block["is_error"]?.bool != true, result: String(text.prefix(2000)))
            }
        case "result":
            let text = message["result"]?.string ?? ""
            if message["is_error"]?.bool == true || (message["subtype"]?.string ?? "success") != "success" { return [.finished(.failed(text.isEmpty ? "Claude Code ended with \(message["subtype"]?.string ?? "an error")." : text))] }
            return [.finished(.completed(text))]
        default: return []
        }
    }

    static func summary(_ input: JSONValue?, limit: Int = 300) -> String {
        let key = ["command", "file_path", "path", "pattern", "url", "query"].first { input?[$0]?.string != nil }
        return String((key.flatMap { input?[$0]?.string } ?? input?.json ?? "").prefix(limit))
    }
}

final class ClaudeSession: AgentSession {
    let updates: AsyncStream<AgentUpdate>
    private let process: AgentProcess
    private let config: URL
    private let interrupted = OSAllocatedUnfairLock(initialState: false)
    private let pump = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(process: AgentProcess, config: URL) {
        let (updates, sink) = AsyncStream<AgentUpdate>.makeStream(bufferingPolicy: .unbounded)
        self.updates = updates; self.process = process; self.config = config
        let task = Task { [interrupted] in
            var parser = ClaudeParser(), ended = false
            for await line in process.lines {
                if process.overflowed { break }
                for update in parser.parse(line) {
                    guard case .finished = update else { sink.yield(update); continue }
                    guard !ended else { continue }
                    ended = true
                    sink.yield(update)
                    // `claude -p` can idle for background work after its result; the result is final, so do not wait for that.
                    let grace: Duration = parser.refused ? .zero : .seconds(5)
                    Task { try? await Task.sleep(for: grace); await process.stop() }
                }
            }
            let status = await process.waitForExit()
            let tail = process.stderrTail
            if ended {}
            else if interrupted.withLock({ $0 }) { sink.yield(.finished(.interrupted)) }
            else if process.overflowed { sink.yield(.finished(.failed("Claude Code wrote more than \(AgentProcess.maxTotal >> 20) MB of output, so Rick stopped it."))) }
            else { sink.yield(.finished(.failed("Claude Code exited (status \(status)) before it finished." + (tail.isEmpty ? "" : " " + String(tail.suffix(400)))))) }
            sink.finish()
        }
        pump.withLock { $0 = task }
    }

    func respond(_ approvalID: String, allow: Bool) async {}

    func interrupt() async {
        interrupted.withLock { $0 = true }
        process.signal(SIGINT)
        Task { [process] in try? await Task.sleep(for: .seconds(5)); await process.stop() }
    }

    func close() async {
        await process.stop()
        await pump.withLock { $0 }?.value
        try? FileManager.default.removeItem(at: config)
    }
}

extension ClaudeAdapter {
    /// The same limits as Rick's own shell tool: past them a person cannot really read what they are allowing.
    static let reviewableCharacters = 2000, reviewableLines = 30

    private static func unreviewable(_ text: String) -> String? {
        text.count > reviewableCharacters || text.split(separator: "\n", omittingEmptySubsequences: false).count > reviewableLines
            ? "That is too long for the user to review (max \(reviewableCharacters) characters, \(reviewableLines) lines), so it was declined. Split it up." : nil
    }

    private static func marked(_ text: String, _ mark: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { mark + $0 }.joined(separator: "\n")
    }

    private static func replacement(_ edit: JSONValue?) -> String {
        marked(edit?["old_string"]?.string ?? "", "- ") + "\n" + marked(edit?["new_string"]?.string ?? "", "+ ") + (edit?["replace_all"]?.bool == true ? "\n(every occurrence)" : "")
    }

    /// What a file change would put on disk: the content of a write, or the lines an edit removes and adds. Empty when the input names no content.
    static func change(_ tool: String, _ input: JSONValue?) -> String {
        switch tool {
        case "Write":
            guard let content = input?["content"]?.string else { return "" }
            return "Writes \(content.split(separator: "\n", omittingEmptySubsequences: false).count) lines, \(content.count) characters:\n" + content
        case "Edit": return input?["old_string"] == nil && input?["new_string"] == nil ? "" : replacement(input)
        case "MultiEdit": return (input?["edits"]?.array ?? []).enumerated().map { "Edit \($0 + 1):\n" + replacement($1) }.joined(separator: "\n")
        default:
            guard let source = input?["new_source"]?.string else { return "" }
            return "Cell \(input?["cell_id"]?.string ?? "new") (\(input?["edit_mode"]?.string ?? "replace")):\n" + source
        }
    }

    /// What Claude Code's permission prompt call means to the approver. A command becomes a `shell` ask, so the hardline list reads all of it.
    /// The card shows the whole thing, and a request too long to review is refused instead of clipped, because the call that runs is the whole input.
    public static func approval(tool: String, input: String, toolUseID: String) -> AgentApproval {
        let parsed = JSONValue.parse(Data(input.utf8))
        let id = String(toolUseID.prefix(128))
        switch tool {
        case "Bash":
            let command = parsed?["command"]?.string ?? input
            return AgentApproval(id: id, tool: "shell", action: "agent", summary: "Claude Code wants to run: " + command, toolID: id, refusal: unreviewable(command))
        case "Edit", "Write", "MultiEdit", "NotebookEdit":
            let target = ClaudeParser.summary(parsed, limit: .max), body = change(tool, parsed)
            return AgentApproval(id: id, tool: "claude", action: "edit", summary: "Claude Code wants to change " + target + (body.isEmpty ? "" : "\n\n" + body), toolID: id, refusal: unreviewable(target + "\n" + body))
        default:
            let name = String(tool.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }.prefix(64))
            let detail = ClaudeParser.summary(parsed, limit: .max)
            return AgentApproval(id: id, tool: "claude", action: name.isEmpty ? "tool" : name, summary: "Claude Code wants to use \(name): " + detail, toolID: id, refusal: unreviewable(detail))
        }
    }
}
