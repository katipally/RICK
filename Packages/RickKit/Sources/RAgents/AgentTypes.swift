import Foundation
import RChat

public enum AgentKind: String, CaseIterable, Codable, Sendable {
    case claude, codex

    public var title: String { self == .claude ? "Claude Code" : "Codex" }
    public var loginCommand: String { self == .claude ? "claude auth login" : "codex login" }

    /// What Rick cannot switch off in this CLI, said at the start of every run. Neither CLI offers a supported way to leave out the owner's own allow rules
    /// and keep the stored login, so those rules run before Rick's approver is asked.
    public var ownRules: String {
        switch self {
        case .claude: "Claude Code's own allow rules (~/.claude/settings.json) still apply: what they allow, and its reads, run without asking Rick. Rick lists those steps as allowed by agent-policy."
        case .codex: "Codex's own rules (~/.codex/rules) still apply: what they allow runs without asking Rick, and Codex edits files in its working folder under its workspace-write sandbox without asking. Rick lists those steps as allowed by agent-policy."
        }
    }
}

public struct AgentProbe: Sendable, Equatable {
    public var installed: Bool
    public var version: String?
    /// Nil when the CLI would not say.
    public var loggedIn: Bool?
    public var detail: String
    public init(installed: Bool, version: String? = nil, loggedIn: Bool? = nil, detail: String) { self.installed = installed; self.version = version; self.loggedIn = loggedIn; self.detail = detail }
}

public struct AgentTurn: Sendable, Equatable {
    public var prompt: String
    public var cwd: URL
    public var taskID: TaskID
    /// The CLI's own session id from an earlier run of this task.
    public var resume: String?
    public init(prompt: String, cwd: URL, taskID: TaskID, resume: String? = nil) { self.prompt = prompt; self.cwd = cwd; self.taskID = taskID; self.resume = resume }
}

/// Something the agent will not do without an answer. `tool` is `shell` for commands, so the hardline list applies to them.
public struct AgentApproval: Sendable, Equatable {
    public var id: String
    public var tool: String
    public var action: String
    public var summary: String
    /// The agent's own id for the step this answer unlocks, so its audit trail closes when that step reports.
    public var toolID: String?
    /// Set when the request cannot be shown whole, so it is declined with this reason instead of asked.
    public var refusal: String?
    public init(id: String, tool: String, action: String, summary: String, toolID: String? = nil, refusal: String? = nil) {
        self.id = id; self.tool = tool; self.action = action; self.summary = summary; self.toolID = toolID; self.refusal = refusal
    }
}

public enum AgentEnd: Sendable, Equatable {
    case completed(String)
    case failed(String)
    case interrupted
}

/// What every adapter reduces its CLI's stream to.
public enum AgentUpdate: Sendable, Equatable {
    case session(String)
    case text(String)
    case toolStarted(id: String, name: String, argument: String, risk: Risk)
    case toolFinished(id: String, name: String, ok: Bool, result: String)
    case approval(AgentApproval)
    case notice(String)
    /// The agent's turn is over. Arrives once, as soon as the end is known, which can be before the process has exited.
    case finished(AgentEnd)
}

public enum AgentError: Error, LocalizedError, Equatable {
    case notInstalled(AgentKind)
    case notLoggedIn(AgentKind)
    case refused(String)
    case failedToStart(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let kind): "\(kind.title) is not installed, or Rick cannot find `\(kind.rawValue)`. Install it, then run: \(kind.loginCommand)"
        case .notLoggedIn(let kind): "\(kind.title) is not logged in. Run: \(kind.loginCommand)"
        case .refused(let reason), .failedToStart(let reason): reason
        }
    }
}

public protocol AgentAdapter: Sendable {
    var kind: AgentKind { get }
    /// Reads `--version` and the login state. Never starts a model turn.
    func probe() async -> AgentProbe
    /// Launches the CLI on the turn and returns once it is running. Throws `AgentError`; nothing is left running when it does.
    func start(_ turn: AgentTurn) async throws -> any AgentSession
}

public protocol AgentSession: Sendable {
    /// Carries one `.finished`, and ends when the CLI process has exited.
    var updates: AsyncStream<AgentUpdate> { get }
    func respond(_ approvalID: String, allow: Bool) async
    /// Asks the agent to end its turn. `close` is still needed.
    func interrupt() async
    /// Stops the CLI and everything it started. Safe to call twice.
    func close() async
}
