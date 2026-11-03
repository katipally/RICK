import RChat

/// What Rick is doing right now, as a short title.
struct WorkingStatus: Equatable {
    var title: String

    static let thinking = WorkingStatus(title: "Thinking")
    static let writing = WorkingStatus(title: "Writing answer")
    static let maxDetailLength = 36

    private enum Detail { case none, whole, afterAction, operation }

    private static let operations = ["type": "Typing", "replace": "Typing", "press": "Pressing a control", "focus": "Focusing a control", "scroll": "Scrolling",
                                     "choose": "Choosing a menu item", "send": "Sending a shortcut", "close": "Closing a window", "raise": "Raising a window", "open": "Opening an app"]

    /// Only the operation and the app. A step's target can name what was typed, so it is never shown.
    private static func operation(of line: String) -> String {
        guard let phrase = line.split(separator: " ").first.flatMap({ operations[$0.lowercased()] }) else { return "Using your Mac" }
        let parts = line.replacingOccurrences(of: "“[^”]*(?:”|$)", with: "", options: .regularExpression).components(separatedBy: " · ")
        guard parts.count == 2, let app = parts.last, !app.isEmpty else { return phrase }
        return "\(phrase) in \(app.count > maxDetailLength ? String(app.prefix(maxDetailLength - 1)) + "…" : app)"
    }

    /// Tool names are the strings steps report through `ToolTrace`. Tools that report `"<action> <detail>"`
    /// drop the action word; tools whose argument is private text (mail, clipboard) show none, and Mac actions show the operation and app only.
    static func tool(_ name: String, argument: String) -> WorkingStatus {
        let (title, detail): (String, Detail) = switch name {
        case "shell": ("Running a command", .afterAction)
        case "files": ("Working with files", .afterAction)
        case "web": (argument.hasPrefix("fetch") ? "Reading a page" : "Searching the web", .afterAction)
        case "calendar": ("Checking your calendar", .afterAction)
        case "reminders": ("Checking reminders", .afterAction)
        case "apps": ("Checking your apps", .afterAction)
        case "shortcuts": ("Running a shortcut", .afterAction)
        case "mail": ("Working with mail", .none)
        case "messages": ("Working with messages", .none)
        case "contacts": ("Looking up contacts", .none)
        case "clipboard": ("Using the clipboard", .none)
        case "notify": ("Sending a notification", .none)
        case "computer", "act": ("Using your Mac", .operation)
        case "decide": ("Using your Mac", .none)
        case "observe", "screen_context": ("Reviewing your screen", .whole)
        case "window_dom": ("Using the browser", .none)
        case "verify", "verify_task", "verify_window_dom": ("Checking the result", .none)
        case "desktop_worker": ("Delegating", .whole)
        case "read_skill": ("Reading a skill", .whole)
        case "find_mcp_tools", "call_mcp_tool": ("Calling a tool", .whole)
        case _ where name.hasPrefix("mcp_"): ("Calling a tool", .whole)
        default: ("Working", .none)
        }
        let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if detail == .operation { return WorkingStatus(title: operation(of: line)) }
        let text = switch detail {
        case .none, .operation: ""
        case .whole: line
        case .afterAction: line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        }
        guard !text.isEmpty else { return WorkingStatus(title: title) }
        let shown = text.count > maxDetailLength ? String(text.prefix(maxDetailLength - 1)) + "…" : text
        return WorkingStatus(title: "\(title): \(shown)")
    }
}

extension WorkingStatus {
    /// `nil` means the event does not change what Rick is doing.
    init?(_ event: RickEvent) {
        switch event {
        case .turnStarted, .thinkingSnapshot: self = .thinking
        case .textSnapshot(let text) where !text.isEmpty: self = .writing
        case .toolStarted(let name, _, _, let argument): self = .tool(name, argument: argument ?? "")
        default: return nil
        }
    }
}
