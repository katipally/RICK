import Darwin
import Foundation
import RChat
import REngine
import RHome

struct Commands {
    let env: CLIEnvironment
    private var args = try! Args([])

    init(env: CLIEnvironment) { self.env = env }

    mutating func dispatch(_ arguments: [String]) async -> Exit {
        do {
            args = try Args(arguments)
            let words = args.words
            guard let name = words.first else { env.out(helpText + "\n"); return args.flags.contains("help") ? .completed : .usage }
            if args.flags.contains("help") { env.out(helpText + "\n"); return .completed }
            let rest = Array(words.dropFirst())
            switch name {
            case "run": return try await run(rest)
            case "chat": return try await chat()
            case "resume": return try await resume(rest)
            case "sessions": return try await sessions(rest)
            case "approvals": return try await approvals()
            case "approve": return try await approve(rest)
            case "tools": return try await tools(rest)
            case "skills": return try await skills(rest)
            case "audit": return try await audit()
            case "undo": return try await undo(rest)
            case "doctor": return try await doctor()
            case "app": return try await app(rest)
            case "logs": return try await logs()
            case "mcp" where rest.first == "list": return try mcpList()
            case "mcp" where rest.first == "serve": return await mcpServe()
            case "agents": return try await agents()
            case "mcp", "routines", "waits", "stay-awake", "pair": throw Failure(exit: .usage, message: "rick \(name)\(rest.first.map { " " + $0 } ?? "") is not available yet.")
            default: throw Failure(exit: .usage, message: "Unknown command \(name). Run: rick --help")
            }
        } catch let failure as Failure {
            env.err(failure.message + "\n"); return failure.exit
        } catch let invalid as Args.Invalid {
            env.err(invalid.message + "\n"); return .usage
        } catch let error as EngineError {
            env.err(error.message + "\n")
            return error.code == .usage || error.code == .unsupported ? .usage : .failed
        } catch let error as ClientError {
            env.err(error.localizedDescription + "\n"); return .engineDown
        } catch is CancellationError {
            return .interrupted
        } catch {
            env.err(error.localizedDescription + "\n"); return .failed
        }
    }

    private var output: Output { args.flags.contains("stream-json") ? .stream : args.flags.contains("json") ? .json : .human }

    // MARK: connecting

    private func connect(launch: Bool = true) async throws -> EngineClient {
        func attempt() async throws -> EngineClient { try await EngineClient.connect(path: env.socketPath ?? SocketLocation.discover(home: env.home), name: "rick") }
        do { return try await attempt() }
        catch ClientError.unreachable(let why) {
            guard launch, !args.flags.contains("no-launch") else { throw Failure(exit: .engineDown, message: why + " Start Rick with: rick app start") }
            env.err("Engine not running, launching Rick.app\n")
            guard await env.launchApp() else { throw Failure(exit: .engineDown, message: "Could not launch Rick.app. Open it once from Applications.") }
            let deadline = ContinuousClock.now + env.launchWait
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
                if let client = try? await attempt() { return client }
            }
            throw Failure(exit: .engineDown, message: "Rick.app started but its engine did not answer within \(env.launchWait.components.seconds) s. Run: rick doctor")
        } catch ClientError.disconnected {
            throw Failure(exit: .engineDown, message: "The engine refused this client. The rick command and Rick.app must be signed by the same team. Run: rick doctor")
        }
    }

    private func task(_ payload: Payload) throws -> TaskRecord {
        guard case .task(let record) = payload else { throw Failure(exit: .failed, message: "The engine sent an unexpected reply.") }
        return record
    }

    private func print<T: Encodable>(_ value: T) throws { env.out(String(decoding: try EventEnvelope.encoder.encode(value), as: UTF8.self) + "\n") }

    // MARK: tasks

    private func follow(_ record: TaskRecord, on client: EngineClient, since: UInt64) async -> Exit {
        if output == .human { env.err("task \(record.id) origin=\(record.origin)\n") }
        let summary = await Follower(client: client, env: env, output: output, noWait: args.flags.contains("no-wait"), taskID: record.id).run(since: since)
        if output == .json { try? print(Summary(task_id: summary.taskID, status: summary.status.rawValue, result: summary.text, steps: summary.steps, rounds: summary.rounds, limit: summary.limit?.rawValue, approvals: summary.approvals, exit: Int(summary.exit.rawValue))) }
        return summary.exit
    }

    private struct Summary: Encodable { let task_id: String, status: String, result: String, steps: Int, rounds: Int, limit: String?, approvals: [String], exit: Int }

    private func prompt(_ rest: [String]) async throws -> String {
        var text = rest.joined(separator: " ")
        if rest == ["-"] {
            var lines: [String] = []
            while let line = await env.readLine() { lines.append(line) }
            text = lines.joined(separator: "\n")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(exit: .usage, message: "Give a prompt: rick run \"what to do\", or - to read it from stdin.") }
        return text
    }

    private func run(_ rest: [String]) async throws -> Exit {
        let goal = try await prompt(rest)
        let budget = try args.budget(), model = try args.model(), agent = try args.agent(), folder = try args.folder()
        let client = try await connect()
        defer { client.close() }
        let record = try task(try await client.request(.run(goal: goal, options: RunOptions(surface: env.surface, unattended: args.flags.contains("unattended"), budget: budget, model: model, agent: agent, cwd: folder))))
        return await follow(record, on: client, since: 0)
    }

    private func resume(_ rest: [String]) async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        var id = rest.first
        if args.flags.contains("last") || id == nil {
            guard case .tasks(let all) = try await client.request(.tasks(limit: 100)), let latest = all.first(where: { $0.status != .running && $0.status != .completed }) else { throw Failure(exit: .failed, message: "No task to resume.") }
            id = latest.id
        }
        let record = try task(try await client.request(.resume(task: id!, surface: env.surface)))
        return await follow(record, on: client, since: try args.number("since").map(UInt64.init) ?? record.lastSeq)
    }

    private func chat() async throws -> Exit {
        let budget = try args.budget(), model = try args.model()
        var history: [Turn] = []
        var launch = true
        while !Task.isCancelled {
            if env.interactive { env.err("you> ") }
            guard let line = await env.readLine()?.trimmingCharacters(in: .whitespaces) else { break }
            if line.isEmpty { continue }
            if line == "/exit" || line == "/quit" { break }
            let client = try await connect(launch: launch)
            launch = false
            defer { client.close() }
            let record = try task(try await client.request(.run(goal: line, options: RunOptions(surface: env.surface, history: history, unattended: args.flags.contains("unattended"), budget: budget, model: model))))
            let summary = await Follower(client: client, env: env, output: output == .stream ? .stream : .human, noWait: args.flags.contains("no-wait"), taskID: record.id).run(since: 0)
            if summary.exit == .engineDown || summary.exit == .interrupted || summary.exit == .needsApproval { return summary.exit }
            history += [Turn(role: .user, text: line), Turn(role: .assistant, text: summary.text)]
            while history.reduce(0, { $0 + $1.text.count }) > 24_000, history.count > 2 { history.removeFirst(2) }
        }
        return Task.isCancelled ? .interrupted : .completed
    }

    private func sessions(_ rest: [String]) async throws -> Exit {
        switch rest.first ?? "list" {
        case "list":
            let client = try await connect()
            defer { client.close() }
            guard case .tasks(let all) = try await client.request(.tasks(limit: try args.number("limit") ?? 20)) else { return .failed }
            if output != .human { try print(all) }
            else if all.isEmpty { env.out("No tasks yet.\n") }
            else { env.out(Layout.table(["ID", "SURFACE", "STATUS", "GOAL"], all.map { [$0.id, $0.origin, $0.status.rawValue, $0.goal] }, width: env.width)) }
        case "show":
            guard rest.count == 2 else { throw Failure(exit: .usage, message: "Usage: rick sessions show ID") }
            let client = try await connect()
            defer { client.close() }
            let record = try task(try await client.request(.task(id: rest[1])))
            if output != .human { try print(record) }
            else { env.out("\(record.id)  \(record.origin)  \(record.status.rawValue)\ngoal: \(record.goal)\nprogress: \(record.progress)\n" + (record.report.isEmpty ? "" : "\n\(record.report)\n")) }
        default: throw Failure(exit: .usage, message: "rick sessions \(rest[0]) is not available yet.")
        }
        return .completed
    }

    // MARK: approvals

    private func approvals() async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        guard case .approvals(let pending) = try await client.request(.approvals) else { return .failed }
        if output != .human { try print(pending) }
        else if pending.isEmpty { env.out("Nothing waiting.\n") }
        else { env.out(Layout.table(["ID", "TASK", "RISK", "WHAT"], pending.map { [$0.id, $0.taskID ?? "-", $0.risk.rawValue, $0.summary] }, width: env.width)) }
        return .completed
    }

    private func approve(_ rest: [String]) async throws -> Exit {
        guard args.flags.contains("allow") != args.flags.contains("deny") else { throw Failure(exit: .usage, message: "Say which: rick approve [ID] --allow or --deny.") }
        let client = try await connect()
        defer { client.close() }
        var id = rest.first
        if id == nil {
            guard case .approvals(let pending) = try await client.request(.approvals), pending.count == 1 else { throw Failure(exit: .usage, message: "Name the approval: rick approvals lists them.") }
            id = pending[0].id
        }
        let decision: ApprovalDecision = args.flags.contains("allow") ? .allowOnce : .deny
        guard case .answered(let accepted) = try await client.request(.approve(id: id!, decision: decision, surface: env.surface)) else { return .failed }
        if accepted { env.out("\(args.flags.contains("allow") ? "allowed" : "denied") \(id!)\n"); return .completed }
        throw Failure(exit: .failed, message: "stale: \(id!) was already answered or expired.")
    }

    // MARK: tools, skills, audit, undo

    private func tools(_ rest: [String]) async throws -> Exit {
        switch rest.first ?? "list" {
        case "list":
            let client = try await connect()
            defer { client.close() }
            guard case .named(let list) = try await client.request(.tools) else { return .failed }
            if output != .human { try print(list) } else { env.out(Layout.table(["TOOL", "WHAT"], list.map { [$0.name, $0.detail] }, width: env.width)) }
            return .completed
        case "call":
            guard rest.count >= 2 else { throw Failure(exit: .usage, message: "Usage: rick tools call NAME '{\"field\":\"value\"}'") }
            let json = rest.count > 2 ? rest.dropFirst(2).joined(separator: " ") : "{}"
            let client = try await connect()
            defer { client.close() }
            let record = try task(try await client.request(.toolCall(name: rest[1], json: json, surface: env.surface)))
            return await follow(record, on: client, since: 0)
        default: throw Failure(exit: .usage, message: "Usage: rick tools [list | call NAME JSON]")
        }
    }

    private func skills(_ rest: [String]) async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        switch (rest.first ?? "list", rest.dropFirst().first) {
        case ("list", _):
            guard case .named(let list) = try await client.request(.skills) else { return .failed }
            if output != .human { try print(list) } else { env.out(Layout.table(["SKILL", "WHAT"], list.map { [$0.name, $0.detail] }, width: env.width)) }
        case ("show", let name?):
            guard case .text(let body) = try await client.request(.skillShow(name: name)) else { return .failed }
            env.out(body + (body.hasSuffix("\n") ? "" : "\n"))
        case ("install", let path?):
            let absolute = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
            guard case .text(let name) = try await client.request(.skillInstall(path: (absolute as NSString).standardizingPath)) else { return .failed }
            env.out("installed \(name)\n")
        case ("rm", let name?):
            _ = try await client.request(.skillRemove(name: name))
            env.out("removed \(name)\n")
        default: throw Failure(exit: .usage, message: "Usage: rick skills [list | show NAME | install PATH | rm NAME]")
        }
        return .completed
    }

    private func audit() async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        guard case .audit(let rows) = try await client.request(.audit(limit: try args.number("limit") ?? 30)) else { return .failed }
        if output != .human { try print(rows); return .completed }
        if rows.isEmpty { env.out("The audit log is empty.\n"); return .completed }
        let clock = Date.FormatStyle(date: .abbreviated, time: .standard)
        env.out(Layout.table(["WHEN", "TASK", "ACTION", "DECISION", "BY", "WHAT"], rows.map { [$0.entry.at.formatted(clock), $0.entry.taskID.map { String($0.prefix(8)) } ?? "-", "\($0.entry.tool).\($0.entry.action)", $0.entry.decision.rawValue + ($0.entry.phase == .finished ? " (done)" : ""), $0.entry.decidedBy, $0.entry.summary] }, width: env.width))
        return .completed
    }

    private func undo(_ rest: [String]) async throws -> Exit {
        guard rest.count == 1 else { throw Failure(exit: .usage, message: "Usage: rick undo ID") }
        let client = try await connect()
        defer { client.close() }
        guard case .text(let said) = try await client.request(.undo(id: rest[0])) else { return .failed }
        env.out(said + "\n")
        return .completed
    }

    // MARK: engine host

    private func doctor() async throws -> Exit {
        var checks: [DoctorCheck] = []
        let path = env.socketPath ?? SocketLocation.discover(home: env.home)
        checks.append(DoctorCheck("app", env.appRunning() ? .ok : .warn, env.appRunning() ? "Rick.app is running" : "Rick.app is not running"))
        checks.append(DoctorCheck("socket", FileManager.default.fileExists(atPath: path) ? .ok : .warn, path))
        if let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage {
            let gigabytes = Double(free) / 1_000_000_000
            checks.append(DoctorCheck("disk", gigabytes < 1 ? .fail : gigabytes < 3 ? .warn : .ok, String(format: "%.1f GB free", gigabytes)))
        }
        var down = false
        do {
            let client = try await connect(launch: false)
            defer { client.close() }
            if case .doctor(let remote) = try await client.request(.doctor) { checks += remote }
        } catch let failure as Failure { down = true; checks.append(DoctorCheck("engine", .fail, failure.message)) }
        if output != .human { try print(checks) }
        else {
            let marks: [DoctorCheck.Level: String] = [.ok: "ok  ", .warn: "warn", .fail: "FAIL"]
            for check in checks { env.out("\(Layout.paint(marks[check.level]!, check.level == .ok ? "32" : check.level == .warn ? "33" : "31", env.color))  \(check.name.padding(toLength: 10, withPad: " ", startingAt: 0)) \(check.detail)\n") }
        }
        return down ? .engineDown : checks.contains { $0.level == .fail } ? .failed : .completed
    }

    private func app(_ rest: [String]) async throws -> Exit {
        switch (rest.first, rest.dropFirst().first) {
        case ("start", _):
            let client = try await connect()
            env.out("Rick is running (pid \(client.info.pid)).\n"); client.close()
        case ("status", _):
            let client = try await connect(launch: false)
            defer { client.close() }
            env.out("running pid \(client.info.pid) version \(client.info.version) clients: \(client.info.peers)\n")
        case ("stop", _):
            let client = try await connect(launch: false)
            _ = try await client.request(.quit)
            client.close()
            let path = env.socketPath ?? SocketLocation.discover(home: env.home)
            let deadline = ContinuousClock.now + .seconds(10)
            while FileManager.default.fileExists(atPath: path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
            guard !FileManager.default.fileExists(atPath: path) else { throw Failure(exit: .failed, message: "Rick did not quit within 10 s.") }
            env.out("Rick stopped. Running tasks resume when it starts again.\n")
        case ("login", let action?) where ["on", "off", "status"].contains(action):
            let client = try await connect()
            defer { client.close() }
            guard case .text(let said) = try await client.request(.login(action == "on" ? .enable : action == "off" ? .disable : .status)) else { return .failed }
            env.out(said + "\n")
        default: throw Failure(exit: .usage, message: "Usage: rick app start|stop|status|login on|off|status")
        }
        return .completed
    }

    private func logs() async throws -> Exit {
        let file = env.home.logFile
        guard let handle = try? FileHandle(forReadingFrom: file) else { env.out("No log yet at \(file.path).\n"); return .completed }
        defer { try? handle.close() }
        let wanted = try args.number("limit") ?? 50
        let size = try handle.seekToEnd()
        // Reading the last megabyte bounds the cost of a huge log; fewer lines than asked for come back only if the log is that dense.
        try handle.seek(toOffset: size > 1 << 20 ? size - (1 << 20) : 0)
        let text = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
        env.out(text.split(separator: "\n").suffix(wanted).joined(separator: "\n") + "\n")
        guard args.flags.contains("follow") else { return .completed }
        var offset = try handle.offset()
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(300))
            let end = try handle.seekToEnd()
            if end < offset { offset = 0 }
            try handle.seek(toOffset: offset)
            if let more = try handle.readToEnd(), !more.isEmpty { env.out(String(decoding: more, as: UTF8.self)); offset += UInt64(more.count) }
        }
        return .completed
    }

    /// Claude Code and Codex: whether each is installed and logged in. `rick run --agent` starts one.
    private func agents() async throws -> Exit {
        guard ["list", "probe"].contains(args.words.dropFirst().first ?? "list") else { throw Failure(exit: .usage, message: "Usage: rick agents [list | probe]") }
        let client = try await connect()
        defer { client.close() }
        guard case .doctor(let checks) = try await client.request(.agents) else { return .failed }
        if output != .human { try print(checks) }
        else if checks.isEmpty { env.out("No agents are available in this build.\n") }
        else { env.out(Layout.table(["AGENT", "STATE", "DETAIL"], checks.map { [$0.name, $0.level == .ok ? "ready" : "needs attention", $0.detail] }, width: env.width)) }
        return .completed
    }

    /// An MCP server on stdin and stdout. Stdout carries nothing but MCP messages, so notices go to stderr.
    private func mcpServe() async -> Exit {
        let socket = env.socketPath ?? SocketLocation.discover(home: env.home)
        let server = MCPServer(env: env, approveOnly: args.flags.contains("approve-only"), agentTask: env.variables["RICK_AGENT_TASK"].flatMap { $0.isEmpty ? nil : $0 }) {
            try await EngineClient.connect(path: socket, name: "rick")
        }
        return await server.run()
    }

    private func mcpList() throws -> Exit {
        let servers = (try? Data(contentsOf: env.home.mcp)).flatMap { try? MCPServerConfig.decodeFile($0) } ?? []
        if output != .human { try print(servers.map { ["name": $0.name, "enabled": String($0.enabled), "transport": $0.transport.rawValue] }) }
        else if servers.isEmpty { env.out("No MCP servers configured.\n") }
        else { env.out(Layout.table(["SERVER", "ON", "HOW"], servers.map { [$0.name, $0.enabled ? "yes" : "no", $0.transport == .stdio ? $0.command : $0.url] }, width: env.width)) }
        return .completed
    }
}
