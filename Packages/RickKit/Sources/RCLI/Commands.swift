import Darwin
import Foundation
import RChat
import REngine
import RHome
import RMCP
import RStore
import RTools

struct Commands {
    let env: CLIEnvironment
    private var args = Args()

    init(env: CLIEnvironment) { self.env = env }

    mutating func dispatch(_ arguments: [String]) async -> Exit {
        do {
            if arguments.first == "app", let call = try AppInvocation.parse(Array(arguments.dropFirst())) { return try await appCLI(call) }
            // A browser starts its native messaging host with the extension's origin as the only argument.
            if arguments.first == "nm-host" || arguments.first?.hasPrefix("chrome-extension://") == true {
                let directory = env.home.extensionBridge
                return await Task.detached { ExtensionHost.run(directory: directory) }.value == 0 ? .completed : .failed
            }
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
            case "steer": return try await steer(rest)
            case "stop": return try await stop(rest)
            case "tools": return try await tools(rest)
            case "skills": return try await skills(rest)
            case "routes": return try await routes(rest)
            case "audit": return try await audit()
            case "undo": return try await undo(rest)
            case "doctor": return try await doctor()
            case "app": return try await app(rest)
            case "logs": return try await logs()
            case "mcp" where rest.first == "list": return try mcpList()
            case "mcp" where rest.first == "serve": return await mcpServe()
            case "agents": return try await agents()
            case "routines": return try await routines(rest)
            case "waits": return try await waits(rest)
            case "stay-awake": return try await stayAwake(rest)
            case "extract": return try extract(rest)
            case "mcp": return try await mcpAdmin(rest)
            default: throw Failure(exit: .usage, message: "Unknown command \(name). Run: rick --help")
            }
        } catch let failure as Failure {
            env.err(failure.message + "\n"); return failure.exit
        } catch let invalid as Args.Invalid {
            env.err(invalid.message + "\n"); return .usage
        } catch let invalid as RoutineError {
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
            throw Failure(exit: .engineDown, message: "The engine refused this client. The running Rick build is unsigned or ad-hoc signed, so it refuses every CLI connection (a signed build refuses a rick command from another team the same way). Sign Rick.app and the rick command with your team, or use a signed build. Run: rick doctor")
        }
    }

    private func task(_ payload: Payload) throws -> TaskRecord {
        guard case .task(let record) = payload else { throw Failure(exit: .failed, message: "The engine sent an unexpected reply.") }
        return record
    }

    private func print<T: Encodable>(_ value: T) throws { env.out(String(decoding: try EventEnvelope.encoder.encode(value), as: UTF8.self) + "\n") }

    // MARK: tasks

    private func follow(_ record: TaskRecord, on client: EngineClient, since: UInt64) async -> Exit {
        if output == .human { env.err("task \(record.id) origin=\(record.origin)" + (record.conversation.map { " session=\($0)" } ?? "") + "\n") }
        let summary = await Follower(client: client, env: env, output: output, noWait: args.flags.contains("no-wait"), unattended: args.flags.contains("unattended"), taskID: record.id).run(since: since)
        if output == .json { try? print(Summary(task_id: summary.taskID, session: record.conversation, status: summary.status.rawValue, result: summary.text, steps: summary.steps, rounds: summary.rounds, usage: .init(summary.usage), limit: summary.limit?.rawValue, outcome: summary.verdict?.rawValue, outcome_detail: summary.verdictDetail, approvals: summary.approvals, error: .init(summary), exit: Int(summary.exit.rawValue))) }
        return summary.exit
    }

    private struct Sessions: Encodable { let conversations: [ConversationInfo], tasks: [TaskRecord] }
    /// What the turn's model requests used, with the cached part apart, so a run shows whether its prompt cache held.
    private struct Usage: Encodable {
        let input: Int, cache_write: Int, cache_read: Int, output: Int
        init(_ used: TurnUsage) { (input, cache_write, cache_read, output) = (used.input, used.cacheWrite, used.cacheRead, used.output) }
    }
    /// Why a run failed. `kind` is a model failure kind such as `modelNotFound`, or `failed` for any other failure; `action` is what to do next (`retry`, `openSettings`), if anything.
    private struct RunError: Encodable {
        let kind: String, message: String, action: String?
        init?(_ summary: RunSummary) {
            if let typed = summary.modelFailure { (kind, message, action) = typed }
            else if let failure = summary.failure { (kind, message, action) = ("failed", failure, nil) }
            else { return nil }
        }
    }
    private struct Summary: Encodable { let task_id: String, session: String?, status: String, result: String, steps: Int, rounds: Int, usage: Usage, limit: String?, outcome: String?, outcome_detail: String?, approvals: [String], error: RunError?, exit: Int }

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

    private func refuseUnbuiltFlags() throws {
        guard !args.flags.contains("allow"), !args.flags.contains("deny") else {
            throw Failure(exit: .usage, message: "--allow RULE is not built yet, and Rick will not guess what it meant. Answer approvals with: rick approve ID")
        }
    }

    private func run(_ rest: [String]) async throws -> Exit {
        try refuseUnbuiltFlags()
        let goal = try await prompt(rest)
        let budget = try args.budget(), model = try args.model(), agent = try args.agent(), folder = try args.folder(), session = args.values["session"]
        let client = try await connect()
        defer { client.close() }
        let record = try task(try await client.request(.run(goal: goal, options: RunOptions(surface: env.surface, unattended: args.flags.contains("unattended"), budget: budget, model: model, agent: agent, cwd: folder, session: session))))
        return await follow(record, on: client, since: 0)
    }

    private func resume(_ rest: [String]) async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        var id = rest.first
        if args.flags.contains("last") || id == nil {
            guard case .tasks(let all) = try await client.request(.tasks(limit: 100)), let latest = all.first(where: { !$0.status.isWorking && $0.status != .completed }) else { throw Failure(exit: .failed, message: "No task to resume.") }
            id = latest.id
        }
        let record = try task(try await client.request(.resume(task: id!, surface: env.surface)))
        return await follow(record, on: client, since: try args.number("since").map(UInt64.init) ?? record.lastSeq)
    }

    private func chat() async throws -> Exit {
        try refuseUnbuiltFlags()
        let budget = try args.budget(), model = try args.model(), agent = try args.agent(), folder = try args.folder()
        // An agent keeps its own conversation: each line continues the CLI session of the line before. Rick's own conversation lives in the Notch's History, and each line continues it by its id.
        var session = args.values["session"]
        var launch = true
        while !Task.isCancelled {
            if env.interactive { env.err("you> ") }
            guard let line = await env.readLine()?.trimmingCharacters(in: .whitespaces) else { break }
            if line.isEmpty { continue }
            if line == "/exit" || line == "/quit" { break }
            let client = try await connect(launch: launch)
            launch = false
            defer { client.close() }
            let record = try task(try await client.request(.run(goal: line, options: RunOptions(surface: env.surface, unattended: args.flags.contains("unattended"), budget: budget, model: model, agent: agent, cwd: folder, session: session))))
            let summary = await Follower(client: client, env: env, output: output == .stream ? .stream : .human, noWait: args.flags.contains("no-wait"), taskID: record.id).run(since: 0)
            if summary.exit == .engineDown || summary.exit == .interrupted || summary.exit == .needsApproval { return summary.exit }
            if agent != nil { if summary.exit == .completed { session = record.id } } else { session = record.conversation ?? session }
        }
        return Task.isCancelled ? .interrupted : .completed
    }

    private func sessions(_ rest: [String]) async throws -> Exit {
        switch rest.first ?? "list" {
        case "list":
            let client = try await connect()
            defer { client.close() }
            let limit = try args.number("limit") ?? 20
            guard case .tasks(let all) = try await client.request(.tasks(limit: limit)), case .conversations(let chats) = try await client.request(.conversations(limit: limit)) else { return .failed }
            // A conversation the command line kept is listed by its turns, as a task each; the engine leaves it out of `chats`.
            if output != .human { try print(Sessions(conversations: chats, tasks: all)) }
            else if all.isEmpty && chats.isEmpty { env.out("No tasks yet.\n") }
            else {
                let rows = chats.map { (at: $0.lastActivityAt, row: [$0.id, $0.source, "chat", $0.title]) } + all.map { (at: $0.updatedAt, row: [$0.id, $0.origin, $0.status.rawValue, $0.goal]) }
                env.out(Layout.table(["ID", "SURFACE", "STATUS", "GOAL"], rows.sorted { $0.at > $1.at }.prefix(limit).map(\.row), width: env.width))
            }
        case "show":
            guard rest.count == 2 else { throw Failure(exit: .usage, message: "Usage: rick sessions show ID") }
            let client = try await connect()
            defer { client.close() }
            let record: TaskRecord
            do { record = try task(try await client.request(.task(id: rest[1]))) }
            catch let missing as EngineError where missing.code == .notFound {
                guard case .text(let chat) = try await client.request(.conversation(id: rest[1])) else { return .failed }
                env.out(chat + "\n")
                return .completed
            }
            if output != .human { try print(record) }
            else { env.out("\(record.id)  \(record.origin)  \(record.status.rawValue)\ngoal: \(record.goal)\nprogress: \(record.progress)\n" + (record.report.isEmpty ? "" : "\n\(record.report)\n")) }
        case "rm":
            guard rest.count == 2 else { throw Failure(exit: .usage, message: "Usage: rick sessions rm ID") }
            guard env.terminal else { throw Failure(exit: .usage, message: "Removing a session needs a person at a terminal, and a script cannot do it.") }
            let client = try await connect()
            defer { client.close() }
            let record = try task(try await client.request(.task(id: rest[1])))
            env.err("Remove session \(record.id) (\(record.status.rawValue)) and its events?\n\(Layout.paint(Layout.wrap(record.goal, width: env.width), "1", env.color))\nThe audit log keeps every row it has, and records this removal.\n")
            try await Task.sleep(for: env.armingDelay)
            env.err("Type y to remove: ")
            guard ["y", "yes"].contains(await env.readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? "") else { env.out("kept \(record.id)\n"); return .denied }
            _ = try await client.request(.taskRemove(id: record.id, surface: env.surface, human: true))
            env.out("removed \(record.id)\n")
        case "export":
            guard rest.count == 2 else { throw Failure(exit: .usage, message: "Usage: rick sessions export ID [--out FILE]") }
            let client = try await connect()
            defer { client.close() }
            guard case .text(let body) = try await client.request(.taskExport(id: rest[1])) else { return .failed }
            let named = ((args.values["out"] ?? "rick-session-\(rest[1]).json") as NSString).expandingTildeInPath
            let path = ((named.hasPrefix("/") ? named : FileManager.default.currentDirectoryPath + "/" + named) as NSString).standardizingPath
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { throw Failure(exit: .failed, message: "Could not create \(path): \(String(cString: strerror(errno))). Rick does not overwrite a file; choose another with --out.") }
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).write(contentsOf: Data(body.utf8))
            env.out("wrote \(path)\n")
        default: throw Failure(exit: .usage, message: "Usage: rick sessions [list | show ID | rm ID | export ID [--out FILE]]")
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
        else {
            let indent = "  ", room = env.width.map { max($0 - indent.count, 8) }
            env.out(pending.map { card in
                let wrapped = Layout.wrap(card.summary, width: room).split(separator: "\n", omittingEmptySubsequences: false).map { indent + $0 }.joined(separator: "\n")
                return Layout.wrap("\(card.id)  task \(card.taskID ?? "-")  \(card.risk.rawValue)  \(card.tool) \(card.action)", width: env.width) + "\n\(wrapped)\n"
            }.joined(separator: "\n"))
        }
        return .completed
    }

    /// Shows the card, then needs a person: at a terminal, a typed y after a short wait. A script can only deny, unless the person turned on
    /// Allow scripts to answer approvals in Settings, which the engine checks.
    private func approve(_ rest: [String]) async throws -> Exit {
        let allow = args.flags.contains("allow"), deny = args.flags.contains("deny")
        guard !(allow && deny), allow || deny || env.terminal else { throw Failure(exit: .usage, message: "Say which: rick approve [ID] --allow or --deny.") }
        let client = try await connect()
        defer { client.close() }
        guard case .approvals(let pending) = try await client.request(.approvals) else { return .failed }
        let named = rest.first
        let card: ApprovalCard? = named.map { id in pending.first { $0.id == id } } ?? (pending.count == 1 ? pending[0] : nil)
        guard let id = named ?? card?.id else { throw Failure(exit: .usage, message: "Name the approval: rick approvals lists them.") }
        if let card { env.err("Approval \(card.id): \(card.tool) \(card.action), risk \(card.risk.rawValue)\n\(Layout.paint(Layout.wrap(card.summary, width: env.width), "1", env.color))\n") }
        var decision: ApprovalDecision = deny ? .deny : .allowOnce
        if !deny, env.terminal {
            try await Task.sleep(for: env.armingDelay)
            env.err("Type y to allow: ")
            let typed = await env.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
            if !["y", "yes"].contains(typed ?? "") { decision = .deny }
        }
        guard case .answered(let accepted) = try await client.request(.approve(id: id, decision: decision, surface: env.surface, human: env.terminal)) else { return .failed }
        if accepted { env.out("\(decision == .deny ? "denied" : "allowed") \(id)\n"); return .completed }
        throw Failure(exit: .failed, message: "stale: \(id) was already answered or expired.")
    }

    /// Adds a message to a task that is running now, so it never launches the app: a task it started would not be there.
    private func steer(_ rest: [String]) async throws -> Exit {
        guard rest.count >= 2 else { throw Failure(exit: .usage, message: "Usage: rick steer ID \"message\"") }
        let client = try await connect(launch: false)
        defer { client.close() }
        _ = try await client.request(.steer(task: rest[0], text: rest.dropFirst().joined(separator: " ")))
        env.out("steered \(rest[0])\n")
        return .completed
    }

    private func stop(_ rest: [String]) async throws -> Exit {
        guard rest.count == (args.flags.contains("all") ? 0 : 1) else { throw Failure(exit: .usage, message: "Usage: rick stop ID | rick stop --all") }
        let client = try await connect(launch: false)
        defer { client.close() }
        if let id = rest.first { _ = try await client.request(.stop(task: id)); env.out("stopped \(id)\n") }
        else { _ = try await client.request(.stopAll); env.out("Stopped every running, queued and waiting task. They will not resume.\n") }
        return .completed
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
            let record = try task(try await client.request(.toolCall(name: rest[1], json: json, surface: env.surface, withdrawOnDisconnect: !args.flags.contains("no-wait"))))
            return await follow(record, on: client, since: 0)
        default: throw Failure(exit: .usage, message: "Usage: rick tools [list | call NAME JSON]")
        }
    }

    private func routes(_ rest: [String]) async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        switch (rest.first ?? "list", rest.dropFirst().first) {
        case ("list", _):
            guard case .named(let list) = try await client.request(.routes) else { return .failed }
            if output != .human { try print(list) } else { env.out(Layout.table(["ROUTE", "GOAL"], list.map { [$0.name, $0.detail] }, width: env.width)) }
        case ("rm", let id?):
            _ = try await client.request(.routeRemove(id: id))
            env.out("removed \(id)\n")
        default: throw Failure(exit: .usage, message: "Usage: rick routes [list | rm ID]")
        }
        return .completed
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

    // MARK: stay awake

    private func stayAwake(_ rest: [String]) async throws -> Exit {
        let action: StayAwakeAction
        switch rest.first ?? "status" {
        case "on": action = .on(seconds: try args.seconds("for") ?? 8 * 3600)
        case "off": action = .off
        case "status": action = .status
        default: throw Failure(exit: .usage, message: "Usage: rick stay-awake on [--for 2h] | off | status")
        }
        let client = try await connect()
        defer { client.close() }
        guard case .awake(let since) = try await client.request(.stayAwake(action)) else { return .failed }
        if output != .human { try print(StayAwakeStatus(awake: since != nil, since: since)) }
        else if let since { env.out("Stay-awake is on, since \(since.formatted(date: .omitted, time: .shortened)). The Mac will not sleep on its own until it ends or you run: rick stay-awake off\n") }
        else { env.out("Stay-awake is off. The Mac sleeps as usual.\n") }
        return .completed
    }

    private struct StayAwakeStatus: Encodable { let awake: Bool, since: Date? }

    // MARK: routines and waits

    private func routines(_ rest: [String]) async throws -> Exit {
        let usage = Failure(exit: .usage, message: "Usage: rick routines [list | add NAME [PROMPT] [--remind] --every 30m|--at 08:00 [--days weekdays] [--once TIME] [--when calendar-changes|calendar-lead --lead N|mail-changes|messages-changes|task-finished] [--where mac|anywhere] [--notify always|worth-it|silent] [--minutes N] [--tokens N] [--model PROVIDER:ID] [--retries N] [--park 4h] | show ID | path | validate PATH | reload | approve ID | on ID | off ID | rm ID | run ID | runs ID]")
        switch rest.first ?? "list" {
        case "path": env.out(env.home.routines.path + "\n"); return .completed
        case "validate":
            guard let path = rest.dropFirst().first else { throw usage }
            return try validate(path)
        default: break
        }
        var draft: RoutineDraft?
        if rest.first == "add" {
            guard rest.count >= (args.flags.contains("remind") ? 2 : 3) else { throw usage }
            draft = try args.routine(name: rest[1], prompt: rest.dropFirst(2).joined(separator: " "))
        }
        let client = try await connect()
        defer { client.close() }
        switch (rest.first ?? "list", rest.dropFirst().first) {
        case ("list", _):
            guard case .routines(let all) = try await client.request(.routines) else { return .failed }
            if output != .human { try print(all) }
            else if all.isEmpty { env.out("Nothing scheduled. Add a routine: rick routines add \"Morning calendar\" \"Read my calendar and tell me what is on\" --at 08:00 --days weekdays\n") }
            else { env.out(Layout.table(["ID", "KIND", "NAME", "FILE", "WHEN", "NEXT", "LAST"], all.map { [$0.id, Self.kind($0), $0.name, Self.file($0), Self.when($0), Self.next($0), Self.last($0)] }, width: env.width)) }
        case ("show", let id?):
            guard case .routines(let all) = try await client.request(.routines) else { return .failed }
            guard let routine = all.first(where: { $0.id == id }) else { throw Failure(exit: .failed, message: "No routine has the id \(id).") }
            guard let file = routine.file else { throw Failure(exit: .failed, message: "\(id) is not a file. Reminders, timers, follow-ups and routines Rick keeps for itself have none.") }
            let url = env.home.root.appendingPathComponent(file.path)
            guard let text = try? Self.read(url) else { throw Failure(exit: .failed, message: "Cannot read \(url.path). Run: rick routines reload") }
            if output != .human { try print(ShownFile(id: id, path: url.path, hash: file.hash, text: text)) } else { env.out(url.path + "\n\n" + text + (text.hasSuffix("\n") ? "" : "\n")) }
        case ("reload", _):
            _ = try await client.request(.routineReload)
            env.out("reloaded\n")
        case ("approve", let id?):
            if env.interactive { env.err("A card with the exact commands is waiting for you in Rick. Allow it there, or with: rick approve\n") }
            _ = try await client.request(.routineApprove(id: id))
            env.out("\(id) approved\n")
        case ("add", _):
            if env.interactive, draft?.action == .prompt { env.err("A card with the whole routine is waiting for you in Rick. Allow it there, or with: rick approve\n") }
            guard case .routine(let routine) = try await client.request(.routineAdd(draft!)) else { return .failed }
            if output != .human { try print(routine) } else { env.out("added \(routine.id): \(Self.when(routine)), next \(Self.next(routine))\n") }
        case ("on", let id?), ("off", let id?):
            if rest[0] == "on", env.interactive, try await Self.runsPrompt(id, client) { env.err("A card with the routine is waiting for you in Rick. Allow it there, or with: rick approve\n") }
            _ = try await client.request(.routineSet(id: id, enabled: rest[0] == "on"))
            env.out("\(id) \(rest[0])\n")
        case ("rm", let id?):
            _ = try await client.request(.routineRemove(id: id))
            env.out("removed \(id)\n")
        case ("run", let id?):
            _ = try await client.request(.routineRun(id: id))
            env.out("\(id) started now, by the same rules as at its time but with no check. Follow it with: rick sessions\n")
        case ("runs", let id?):
            guard case .routineRuns(let runs) = try await client.request(.routineRuns(id: id, limit: try args.number("limit") ?? 20)) else { return .failed }
            let clock = Date.FormatStyle(date: .abbreviated, time: .shortened)
            if output != .human { try print(runs) }
            else if runs.isEmpty { env.out("No runs yet.\n") }
            else { env.out(Layout.table(["WHEN", "RESULT", "TASK", "NOTE"], runs.map { [$0.startedAt.formatted(clock), Self.result($0), $0.taskID.map { String($0.prefix(8)) } ?? "-", $0.note] }, width: env.width)) }
        default: throw usage
        }
        return .completed
    }

    private struct ShownFile: Encodable { let id: String, path: String, hash: String, text: String }

    /// A routine file's text, read from disk as the engine sees it. At most `RoutineFile.maxBytes`, so a huge file is refused, not loaded.
    private static func read(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: RoutineFile.maxBytes + 1), data.count <= RoutineFile.maxBytes, let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return text
    }

    /// Checks a routine file without the engine: what it would run and when, or every problem with its line. Exit 1 when there is one.
    private func validate(_ path: String) throws -> Exit {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).absoluteURL
        guard let text = try? Self.read(url) else { throw Failure(exit: .failed, message: "Cannot read \(url.path) as a text file of at most \(RoutineFile.maxBytes / 1024) KB.") }
        switch RoutineFile.parse(text, fileName: url.lastPathComponent, kind: url.lastPathComponent == "HEARTBEAT.md" ? .heartbeat : .routine) {
        case .success(let file):
            if output != .human { try print(ValidFile(ok: true, name: file.name, schedule: file.schedule.summary(in: .autoupdatingCurrent), steps: file.steps.count, issues: [])) }
            else { env.out("ok: \(file.name), \(file.schedule.summary(in: .autoupdatingCurrent)), \(file.steps.count) steps\n") }
            return .completed
        case .failure(let failure):
            if output != .human { try print(ValidFile(ok: false, name: nil, schedule: nil, steps: 0, issues: failure.issues)) }
            else { for issue in failure.issues { env.err((issue.line.map { "line \($0): " } ?? "") + issue.message + "\n") } }
            return .failed
        }
    }

    private struct ValidFile: Encodable { let ok: Bool, name: String?, schedule: String?, steps: Int, issues: [RoutineFileIssue] }

    /// The file a routine lives in, with what stops it from running as written.
    private static func file(_ routine: Routine) -> String {
        guard let file = routine.file else { return "-" }
        return (file.path as NSString).lastPathComponent + (file.summary.isBroken ? " [broken]" : "") + (file.summary.needsApproval ? " [needs approval]" : "")
    }

    private static func kind(_ routine: Routine) -> String { routine.action == .remind ? (routine.timer ? "timer" : "reminder") : routine.isFollowUp ? "follow-up" : "routine" }

    /// Whether switching this routine on shows a card, which only one that runs a prompt does.
    private static func runsPrompt(_ id: String, _ client: EngineClient) async throws -> Bool {
        guard case .routines(let all) = try await client.request(.routines) else { return true }
        return all.first { $0.id == id }?.action != .remind
    }

    private static func when(_ routine: Routine) -> String {
        routine.schedule.summary(in: routine.timeZone(system: .autoupdatingCurrent)) + (routine.check.map { " " + $0.summary } ?? "") + (routine.enabled ? "" : " (off)")
    }

    private static func next(_ routine: Routine) -> String {
        guard routine.enabled else { return "off" }
        if routine.notifiedAt != nil, routine.nextAt == nil { return "due" }
        return routine.nextAt?.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: routine.timeZone(system: .autoupdatingCurrent))) ?? "done"
    }

    private static func last(_ routine: Routine) -> String { routine.lastRun.map(result) ?? "never" }

    private static func result(_ run: RoutineRun) -> String {
        switch run.kind {
        case .ran: (run.taskStatus?.rawValue ?? "ran") + (run.taskOutcome.map { $0 == .completed ? "" : " (\($0.rawValue))" } ?? "")
        case .quiet: "quiet, no change"
        case .skipped: "skipped"
        }
    }

    private func waits(_ rest: [String]) async throws -> Exit {
        let client = try await connect()
        defer { client.close() }
        switch (rest.first ?? "list", rest.dropFirst().first) {
        case ("list", _):
            guard case .waits(let all) = try await client.request(.waits) else { return .failed }
            if output != .human { try print(all) }
            else if all.isEmpty { env.out("Nothing is waiting.\n") }
            else {
                let clock = Date.FormatStyle(date: .abbreviated, time: .shortened)
                env.out(Layout.table(["ID", "TASK", "STATE", "UNTIL", "WAITING FOR"], all.map { [$0.id, String($0.taskID.prefix(8)), $0.state.rawValue, $0.state == .pending ? $0.deadlineAt.formatted(clock) : ($0.endedAt?.formatted(clock) ?? "-"), $0.summary] }, width: env.width))
            }
        case ("cancel", let id?):
            _ = try await client.request(.waitCancel(id: id))
            env.out("cancelled \(id)\n")
        default: throw Failure(exit: .usage, message: "Usage: rick waits [list | cancel ID]")
        }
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

    private struct AppResult: Encodable { let ok: Bool, result: String, exit: Int }

    private mutating func appCLI(_ call: AppInvocation) async throws -> Exit {
        args = Args()
        if call.json { args.flags.insert("json") }
        if call.noLaunch { args.flags.insert("no-launch") }
        let client = try await connect()
        defer { client.close() }
        let record = try task(try await client.request(.toolCall(name: "app", json: call.toolJSON, surface: env.surface, withdrawOnDisconnect: true)))
        let summary = await Follower(client: client, env: env, output: output, taskID: record.id).run(since: 0)
        let failed = summary.exit == .completed && AppInvocation.failed(summary.text)
        if output == .json { try print(AppResult(ok: summary.exit == .completed && !failed, result: summary.text, exit: Int(failed ? Exit.failed.rawValue : summary.exit.rawValue))) }
        return failed ? .failed : summary.exit
    }

    /// The content extractor's helper: one file's text as JSON, read in this process so a runaway PDF costs only this process.
    private func extract(_ rest: [String]) throws -> Exit {
        guard rest.count == 1 else { throw Failure(exit: .usage, message: "Usage: rick extract FILE [--limit BYTES]") }
        let (json, succeeded) = ExtractHelper.run(path: rest[0], limit: try args.number("limit") ?? ContentExtractor.documentLimit)
        env.out(json)
        return succeeded ? .completed : .failed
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
        let server = MCPServer(env: env, approveOnly: args.flags.contains("approve-only"), agentTask: env.variables["RICK_AGENT_TASK"].flatMap { $0.isEmpty ? nil : $0 }) {
            // A host cannot show a Failure, so its message becomes the tool result.
            do { return try await connect() } catch let failure as Failure { throw EngineError(.unavailable, failure.message) }
        }
        return await server.run()
    }

    private func mcpAdmin(_ rest: [String]) async throws -> Exit {
        let usage = Failure(exit: .usage, message: "Usage: rick mcp [list | add NAME COMMAND [ARGS...] | add NAME https://URL | rm NAME | test NAME | serve]. Put -- before a command whose arguments start with --. Optional: --protocol 2026-07-28, --client-id ID, --client-secret keychain:NAME")
        switch (rest.first, rest.dropFirst().first) {
        case ("add", let name?):
            var words = Array(rest.dropFirst(2))
            if words.first == "--" { words.removeFirst() }
            guard let target = words.first else { throw usage }
            var server = target.contains("://") ? MCPServerConfig(name: name, transport: .http, url: target) : MCPServerConfig(name: name, transport: .stdio, command: target, args: Array(words.dropFirst()))
            if let version = args.values["protocol"] { server.protocolVersion = version }
            server.clientID = args.values["client-id"] ?? ""; server.clientSecret = args.values["client-secret"] ?? ""
            do { try server.validate() } catch let error as ChatError { throw Failure(exit: .usage, message: error.localizedDescription) }
            let client = try await connect()
            defer { client.close() }
            if env.interactive { env.err("A card with the exact command is waiting for you in Rick. Allow it there, or with: rick approve\n") }
            guard case .text(let done) = try await client.request(.mcpAdd(server)) else { return .failed }
            env.out(done + "\n")
        case ("rm", let name?):
            let client = try await connect()
            defer { client.close() }
            if env.interactive { env.err("A card is waiting for you in Rick. Allow it there, or with: rick approve\n") }
            _ = try await client.request(.mcpRemove(name: name))
            env.out("removed \(name)\n")
        case ("test", let name?):
            let client = try await connect()
            defer { client.close() }
            guard case .named(let tools) = try await client.request(.mcpTest(name: name)) else { return .failed }
            if output != .human { try print(tools) }
            else if tools.isEmpty { env.out("\(name) connected and offers no tools.\n") }
            else { env.out(Layout.table(["TOOL", "WHAT"], tools.map { [$0.name, $0.detail] }, width: env.width)) }
        default: throw usage
        }
        return .completed
    }

    private func mcpList() throws -> Exit {
        let servers = (try? Data(contentsOf: env.home.mcp)).flatMap { try? MCPServerConfig.decodeFile($0) } ?? []
        if output != .human { try print(servers.map { ["name": $0.name, "enabled": String($0.enabled), "transport": $0.transport.rawValue] }) }
        else if servers.isEmpty { env.out("No MCP servers configured.\n") }
        else { env.out(Layout.table(["SERVER", "ON", "HOW"], servers.map { [$0.name, $0.enabled ? "yes" : "no", $0.transport == .stdio ? $0.command : $0.url] }, width: env.width)) }
        return .completed
    }
}
