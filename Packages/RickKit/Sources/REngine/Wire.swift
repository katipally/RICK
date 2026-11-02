import Foundation
import RChat
import RStore

/// What the engine and its clients say to each other: one JSON `Frame` per line. A client starts with `hello` and waits for `helloAck`.
/// Requests carry a client-chosen `id`; replies and stream frames echo it, so one connection can run several at once.
public enum Wire {
    public static let proto = 1
    /// Longest line either side accepts. Longer input closes the connection.
    public static let maxLine = 1 << 20
}

public struct Turn: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable { case user, assistant }
    public var role: Role
    public var text: String
    public init(role: Role, text: String) { self.role = role; self.text = text }
}

public struct RunOptions: Codable, Sendable, Equatable {
    /// Where the task came from, for example `cli:ttys004`. Becomes the task's origin.
    public var surface: String
    /// Earlier turns of an interactive chat. The client holds them; the engine keeps no conversation.
    public var history: [Turn]
    /// Any approval not already granted is denied instead of asked.
    public var unattended: Bool
    /// Limits for this task, or nil for the defaults.
    public var budget: TurnBudget?
    /// A `--model` value such as `anthropic:claude-opus-5-5`, or nil for the route chosen in Settings.
    public var model: String?
    /// `claude` or `codex`: the task is that CLI's whole loop instead of Rick's own model.
    public var agent: String?
    /// The folder an agent works in: absolute, and it must exist.
    public var cwd: String?
    /// With `agent`: the earlier task whose agent session this prompt continues. Its folder is used unless `cwd` is given.
    public var session: TaskID?
    public init(surface: String, history: [Turn] = [], unattended: Bool = false, budget: TurnBudget? = nil, model: String? = nil, agent: String? = nil, cwd: String? = nil, session: TaskID? = nil) {
        self.surface = surface; self.history = history; self.unattended = unattended; self.budget = budget; self.model = model; self.agent = agent; self.cwd = cwd; self.session = session
    }
}

public enum LoginAction: String, Codable, Sendable { case enable, disable, status }

/// `on` holds the Mac awake for `seconds` at most, so it can never stay on by being forgotten.
public enum StayAwakeAction: Codable, Sendable, Equatable { case on(seconds: Int), off, status }

public enum PairAction: Codable, Sendable, Equatable {
    /// Opens a pairing code for five minutes and returns its `rick://pair/...` link.
    case start
    case list
    case revoke(id: String)
    /// Gives Rick the owner's APNs key so it can alert a closed phone app. The key goes to the Keychain and is never shown again.
    case apns(pem: String, keyID: String, teamID: String, bundleID: String)
}

/// Every command a client can send. A new case must be handled by the server's exhaustive switch.
public enum Op: Codable, Sendable, Equatable {
    case run(goal: String, options: RunOptions)
    case resume(task: TaskID, surface: String)
    case stop(task: TaskID)
    /// Adds a message to a running task of Rick's own. It joins the task after the step in progress, as one sent in the Notch during a reply does.
    case steer(task: TaskID, text: String)
    case subscribe(task: TaskID?, since: UInt64)
    /// `human` is the client saying a person at a terminal gave this answer. A script's `allow` also needs the Settings switch for scripts.
    case approve(id: String, decision: ApprovalDecision, surface: String, human: Bool = true)
    case approvals
    case tasks(limit: Int)
    case task(id: TaskID)
    /// Deletes a finished task and its events. The audit log keeps its rows. Only a person at a terminal may ask: `human` is that claim, and a script's is refused.
    case taskRemove(id: TaskID, surface: String, human: Bool)
    /// The task and its events as scrubbed JSON text.
    case taskExport(id: TaskID)
    case audit(limit: Int)
    case undo(id: String)
    case tools
    case toolCall(name: String, json: String, surface: String)
    /// The external agents Rick can start, with whether each is installed and logged in.
    case agents
    /// Claude Code asks, through `rick mcp serve --approve-only`, whether it may use a tool. The answer waits on the same approver as everything else.
    case agentApproval(task: TaskID, tool: String, input: String, toolUseID: String)
    case skills
    case skillShow(name: String)
    case skillInstall(path: String)
    case skillRemove(name: String)
    case doctor
    case login(LoginAction)
    case stayAwake(StayAwakeAction)
    case pair(PairAction)
    case routines
    case routineAdd(RoutineDraft)
    case routineSet(id: String, enabled: Bool)
    case routineRemove(id: String)
    /// Makes the routine due now; it runs by the same rules as a scheduled run.
    case routineRun(id: String)
    case routineRuns(id: String, limit: Int)
    case waits
    case waitCancel(id: String)
    /// Adds an MCP server after a person allows a card showing its exact command. Nothing starts until then.
    case mcpAdd(MCPServerConfig)
    case mcpRemove(name: String)
    /// Connects and lists the server's tools. It never calls one.
    case mcpTest(name: String)
    case quit
}

public struct PendingInfo: Codable, Sendable, Equatable {
    public var id: String, taskID: TaskID?, tool: String, action: String, summary: String, risk: Risk, expiresAt: Date
    public init(id: String, taskID: TaskID?, tool: String, action: String, summary: String, risk: Risk, expiresAt: Date) {
        self.id = id; self.taskID = taskID; self.tool = tool; self.action = action; self.summary = summary; self.risk = risk; self.expiresAt = expiresAt
    }
}

public struct AuditRow: Codable, Sendable, Equatable {
    public var seq: Int64
    public var entry: AuditEntry
    public init(seq: Int64, entry: AuditEntry) { self.seq = seq; self.entry = entry }
}

public struct NamedInfo: Codable, Sendable, Equatable {
    public var name: String, detail: String
    /// The tool's argument schema as JSON, for clients that publish it, such as `rick mcp serve`.
    public var schema: String?
    public init(name: String, detail: String, schema: String? = nil) { self.name = name; self.detail = detail; self.schema = schema }
}

public struct DoctorCheck: Codable, Sendable, Equatable {
    public enum Level: String, Codable, Sendable { case ok, warn, fail }
    public var name: String, level: Level, detail: String
    public init(_ name: String, _ level: Level, _ detail: String) { self.name = name; self.level = level; self.detail = detail }
}

public struct EngineInfo: Codable, Sendable, Equatable {
    public var pid: Int32, version: String, startedAt: Date, running: Int
    /// How clients are vetted, for example `team ABCDE12345` or `unsigned build: every client is refused`.
    public var peers: String
    public init(pid: Int32, version: String, startedAt: Date, running: Int, peers: String) {
        self.pid = pid; self.version = version; self.startedAt = startedAt; self.running = running; self.peers = peers
    }
}

public enum Payload: Codable, Sendable, Equatable {
    case none
    case task(TaskRecord)
    case tasks([TaskRecord])
    /// `truncated`: events before the oldest retained one were pruned, so reload the task before following the tail.
    case subscribed(truncated: Bool)
    case approvals([PendingInfo])
    /// False means another surface answered first.
    case answered(accepted: Bool)
    case audit([AuditRow])
    case text(String)
    case named([NamedInfo])
    case doctor([DoctorCheck])
    /// The answer to `agentApproval`. False also covers "no one answered in time" and "Rick never does this".
    case verdict(allowed: Bool, message: String)
    /// Whether the Mac is held awake: since when, or nil when it is not.
    case awake(since: Date?)
    case routine(Routine)
    case routines([Routine])
    case routineRuns([RoutineRun])
    case waits([WaitRecord])
}

public enum ErrorCode: String, Codable, Sendable { case usage, notFound, unavailable, unsupported, internalError }

/// `overrun`: the client fell too far behind and the stream stopped. Subscribe again with the last `seq` seen.
public enum EndReason: String, Codable, Sendable { case overrun, closed }

public enum Frame: Codable, Sendable, Equatable {
    case hello(proto: Int, client: String)
    case helloAck(proto: Int, info: EngineInfo)
    case request(id: Int, op: Op)
    case ok(id: Int, result: Payload)
    case failure(id: Int, code: ErrorCode, message: String)
    case event(id: Int, envelope: EventEnvelope)
    case end(id: Int, reason: EndReason)

    public func line() throws -> Data { try EventEnvelope.encoder.encode(self) + [0x0A] }
    public static func decode(_ line: Data) throws -> Frame { try EventEnvelope.decoder.decode(Frame.self, from: line) }
}
