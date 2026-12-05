import FoundationModels

/// Which tools every turn sends in full and which wait behind a search (`find`, or the provider's own). The split reads only the names, never the window or the message, so every turn of every conversation lists the same bytes and the prompt cache holds.
public enum ToolDeferral {
    /// The always-loaded set, in the order it is listed. A tool the turn does not have (no model, no task) is simply absent.
    /// The driver's tools are not in it: their schemas are about 11,000 tokens for the core ones, more than the on-device window can carry, so there they are found, not listed. A cloud model lists them in `cloud`.
    /// `automation` is listed because, behind a search, the model put AppleScript into `app` instead.
    public static let core = ["app", "automation", "ask_user", "files", "shell", "web", "browse", "memory", "react", "task", UpdatePlanArguments.toolName, "read_skill", "find"]

    /// What a cloud model lists in full: the driver's core tools, `core` and the tools that answer the daily asks in one call, ahead of `task`. Behind a search the model never looked for them and drove Calendar and Reminders by hand.
    /// Their schemas add roughly 1,400 tokens (estimated from the schema text, not measured), under 4% of the 32,000 window every model with tools has; any other model keeps `core`.
    public static let cloud: [String] = {
        var list = DriverToolNames.core.sorted() + core
        list.insert(contentsOf: ["calendar", "schedule", "watch", "reminders", "contacts", "brief"], at: list.firstIndex(of: "task")!)
        return list
    }()

    /// The tools of `list` the turn has, in its order, and the rest in the order given. O(n).
    public static func split(_ tools: [any Tool], core list: [String] = core) -> (direct: [any Tool], deferred: [any Tool]) {
        let rank = Dictionary(list.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let direct = tools.filter { rank[$0.name] != nil }.sorted { rank[$0.name]! < rank[$1.name]! }
        return (direct, tools.filter { rank[$0.name] == nil })
    }
}
