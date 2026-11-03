import RChat

/// What Rick is doing right now, as a short title and an SF Symbol.
struct WorkingStatus: Equatable {
    var title: String
    var symbol: String

    static let thinking = WorkingStatus(title: "Thinking", symbol: "sparkles")
    static let writing = WorkingStatus(title: "Writing answer", symbol: "pencil")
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
        let (title, symbol, detail): (String, String, Detail) = switch name {
        case "shell": ("Running a command", "terminal", .afterAction)
        case "files": ("Working with files", "folder", .afterAction)
        case "web": (argument.hasPrefix("fetch") ? "Reading a page" : "Searching the web", "globe", .afterAction)
        case "calendar": ("Checking your calendar", "calendar", .afterAction)
        case "reminders": ("Checking reminders", "checklist", .afterAction)
        case "apps": ("Checking your apps", "square.grid.2x2", .afterAction)
        case "shortcuts": ("Running a shortcut", "square.stack.3d.up", .afterAction)
        case "mail": ("Working with mail", "envelope", .none)
        case "messages": ("Working with messages", "message", .none)
        case "contacts": ("Looking up contacts", "person.crop.circle", .none)
        case "clipboard": ("Using the clipboard", "doc.on.clipboard", .none)
        case "notify": ("Sending a notification", "bell", .none)
        case "computer", "act": ("Using your Mac", "cursorarrow.rays", .operation)
        case "decide": ("Using your Mac", "cursorarrow.rays", .none)
        case "observe", "screen_context": ("Reviewing your screen", "eye", .whole)
        case "window_dom": ("Using the browser", "safari", .none)
        case "verify", "verify_task", "verify_window_dom": ("Checking the result", "checkmark.circle", .none)
        case "desktop_worker": ("Delegating", "person.2", .whole)
        case "read_skill": ("Reading a skill", "book", .whole)
        case "find_mcp_tools", "call_mcp_tool": ("Calling a tool", "puzzlepiece.extension", .whole)
        case _ where name.hasPrefix("mcp_"): ("Calling a tool", "puzzlepiece.extension", .whole)
        default: ("Working", "sparkles", .none)
        }
        let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if detail == .operation { return WorkingStatus(title: operation(of: line), symbol: symbol) }
        let text = switch detail {
        case .none, .operation: ""
        case .whole: line
        case .afterAction: line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        }
        guard !text.isEmpty else { return WorkingStatus(title: title, symbol: symbol) }
        let shown = text.count > maxDetailLength ? String(text.prefix(maxDetailLength - 1)) + "…" : text
        return WorkingStatus(title: "\(title): \(shown)", symbol: symbol)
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
