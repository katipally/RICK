import Foundation
import RHome

/// A kind of helper a crew can hold: what it may use, what it is told, what it may spend, and whether it takes over the Mac's screen.
public struct WorkerRole: Sendable, Equatable, Identifiable {
    public struct Budget: Sendable, Equatable {
        public var toolCalls: Int
        public var wallClock: Duration
    }

    public let id: String
    public let title: String
    /// The tools the helper is built with. Tools not here are absent from its list and from `find`, so it cannot reach them.
    public let tools: Set<String>
    /// Added to the helper's own instructions.
    public let prompt: String
    public let budget: Budget
    /// No change, send or save reaches the world: every tool refuses what is not a read.
    public let readOnly: Bool
    /// Works in the apps on screen, so it needs the desktop to itself while it does.
    public let claimsComputer: Bool
    /// Claude Code or Codex does the work in a folder, so Rick's own model runs no turn for it.
    public let handsOff: Bool
    /// Where a named agent's memories are saved, `agent:<id>`. Nil for a base role, which saves to the shared memory.
    public let memoryNamespace: String?

    /// Built in whatever the role, since a plan costs nothing. A helper never asks the user: the crew does, once, when a report does not hold up.
    private static let shared: Set<String> = ["update_plan"]

    public func allows(_ tool: String) -> Bool { tools.contains(tool) || Self.shared.contains(tool) }

    /// A turn that has these limits, for a helper that runs as one.
    public var turnBudget: TurnBudget {
        var limits = TurnBudget()
        if claimsComputer { limits.lengthen() }
        limits.toolCalls = budget.toolCalls
        limits.wallClock = budget.wallClock
        return limits
    }

    public static let research = WorkerRole(id: "research", title: "Research", tools: ["web", "browse", "files", "meeting_search", "brief", "memory", "read_skill"],
        prompt: "You are Rick's research helper, one of several working on parts of one goal. You can read the web, files and meetings, and nothing else: you cannot send, post, save or change anything. Report what you found with its sources, briefly, and say what you could not confirm or what is missing. You cannot ask the user anything.",
        budget: Budget(toolCalls: 60, wallClock: .seconds(10 * 60)), readOnly: true, claimsComputer: false, handsOff: false)

    public static let mail = WorkerRole(id: "mail", title: "Mail", tools: ["mail", "messages", "calendar", "contacts", "read_skill"],
        prompt: "You are Rick's mail helper, one of several working on parts of one goal. You can read mail, messages, the calendar and contacts. Write any message as a draft in your report instead of sending it, unless your brief tells you to send it; every send asks the user and may be declined. Report briefly what you found and drafted, and what is missing. You cannot ask the user anything.",
        budget: Budget(toolCalls: 40, wallClock: .seconds(8 * 60)), readOnly: false, claimsComputer: false, handsOff: false)

    /// The desktop worker's tools and limits, which `desktop_worker` and a crew's Mac helper both use. A side job's calls and time stay under the turn's `ComputerBudget.callLimit` and `timeLimit`, which it shares.
    public static let mac = WorkerRole(id: "mac", title: "Mac", tools: ["computer", "verify_task", "read_skill", "window_dom", "verify_window_dom"], prompt: "",
        budget: Budget(toolCalls: 100, wallClock: .seconds(25 * 60)), readOnly: false, claimsComputer: true, handsOff: false)

    public static let coder = WorkerRole(id: "coder", title: "Coder", tools: [], prompt: "", budget: Budget(toolCalls: 0, wallClock: .seconds(60 * 60)), readOnly: false, claimsComputer: false, handsOff: true)

    public static let all = [research, mail, mac, coder]

    /// A base role by its id, or a named agent by `agent:<id>` while it is in the user's list.
    public init?(id: String?) {
        guard let found = Self.all.first(where: { $0.id == id }) ?? AgentProfiles.current.first(where: { AgentProfiles.namespace(of: $0.id) == id }).flatMap(Self.init(profile:)) else { return nil }
        self = found
    }

    /// The base role with the agent's persona. Its tools are those of the base role that the allowlist names, never more; budget, approvals and read-only stay the base role's.
    public init?(profile: AgentProfile) {
        guard let base = Self.all.first(where: { $0.id == profile.baseRoleID }) else { return nil }
        let allowed = profile.toolAllowlist.isEmpty ? base.tools : base.tools.intersection(profile.toolAllowlist)
        // agents.json is hand-editable, so the folder is named only for a plain slug id and is rebuilt from it, never taken from the file.
        let ownFolder = profile.id.isEmpty || !profile.id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }) ? "" : "Your own folder is ~/.rick/agents/\(profile.id). The files tool reads and writes there and nowhere else under ~/.rick."
        self.init(id: AgentProfiles.namespace(of: profile.id), title: profile.name, tools: allowed, prompt: [base.prompt, profile.prompt, ownFolder].filter { !$0.isEmpty }.joined(separator: "\n"),
                  budget: base.budget, readOnly: base.readOnly, claimsComputer: base.claimsComputer, handsOff: base.handsOff, memoryNamespace: AgentProfiles.namespace(of: profile.id))
    }

    private init(id: String, title: String, tools: Set<String>, prompt: String, budget: Budget, readOnly: Bool, claimsComputer: Bool, handsOff: Bool, memoryNamespace: String? = nil) {
        self.id = id; self.title = title; self.tools = tools; self.prompt = prompt; self.budget = budget
        self.readOnly = readOnly; self.claimsComputer = claimsComputer; self.handsOff = handsOff; self.memoryNamespace = memoryNamespace
    }
}

/// One helper of a crew: its role and the brief it works from. A coder also names the folder and the agent.
public struct CrewMember: Sendable, Equatable {
    public var role: WorkerRole
    public var brief: String
    public var agent: TaskAgent?
    public var directory: String?

    public init(role: WorkerRole, brief: String, agent: TaskAgent? = nil, directory: String? = nil) {
        self.role = role; self.brief = brief; self.agent = agent; self.directory = directory
    }
}
