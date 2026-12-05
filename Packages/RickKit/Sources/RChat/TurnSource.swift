import Foundation

/// Where a turn came from. Every source gets the same prompt and tools; the cases below are the only differences, each there because the source requires it.
public enum TurnSource: String, Sendable, CaseIterable {
    /// Typed in the Notch.
    case notch
    /// Spoken to the Notch.
    case voice
    /// `rick run` or `rick chat`.
    case cli
    /// A background task the chat handed off with `task start`.
    case task
    /// A run of a watch: something the person asked Rick to check again and again.
    case watch
    /// A tool listed or called from outside, such as `rick mcp serve`. No model runs.
    case mcp

    /// What audit rows and approval cards call the asker.
    public var caller: String {
        switch self {
        case .notch, .voice: "chat"
        case .cli: "cli"
        case .task: "task"
        case .watch: "watch"
        case .mcp: "external"
        }
    }

    /// The Notch: a person is at the screen and can see a reply.
    public var isChat: Bool { self == .notch || self == .voice }
    /// Someone can answer a question or an approval card. Nobody is there for a watch.
    public var unattended: Bool { self == .watch }
    /// A loop ends the turn after one warning only where no one watches to say stop. In the Notch and on the command line the model is warned and the person decides.
    public var haltsOnLoop: Bool { self == .task || self == .watch }
    /// Gets `task`. A background task cannot start more, and a watch has no one to report to.
    public var delegates: Bool { self == .notch || self == .voice || self == .cli }
    /// Gets `chat_search`: past chats are private, so only a person's own interactive turn reads them, never background work or a call from outside.
    public var searchesChats: Bool { self == .notch || self == .voice || self == .cli }
    /// The turn's request is what the person typed or said. A task's brief is written by the model and a watch's instructions were saved earlier, so a skill is never learned from them.
    public var isPersonsOwnRequest: Bool { self == .notch || self == .voice || self == .cli }
    /// Gets `ask_user`: the turn parks until the person answers. A watch has nobody to ask, and a call from outside runs no model.
    public var asksUser: Bool { runsModel && !unattended }
    /// A model answers the turn. `mcp` only runs tools.
    public var runsModel: Bool { self != .mcp }
    /// A call from outside the person's chat asks before it reads private data too.
    public var asksReads: Bool { self == .mcp }
    /// Background work a person did not wait for: its result is announced when it ends.
    public var reportsBack: Bool { self == .task || self == .watch }

    /// Tools that make no sense outside a Rick conversation: they need the screen, a chat, a task or a model. Not listed over MCP.
    public static let hiddenFromExternal = DriverToolNames.all.union([
        "desktop_worker",
        "task", "ask_user", "wait_until", "schedule", "watch", "watch_report", "update_plan",
        "card", "board", "walkthrough", "chat_search", "personal", "find", "react"
    ]).union(TurnIntent.selfControlTools)
}

/// Which medium a person's message arrived on. A phone message runs as a `.notch` turn, so tools, prompts and allowances stay the same; only how Rick talks back and the few things below differ.
public enum TurnChannel: String, Sendable, CaseIterable {
    case notch, phone
}
