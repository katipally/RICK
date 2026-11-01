import RChat

/// What Rick is doing right now, as a short title and an SF Symbol.
struct WorkingStatus: Equatable {
    var title: String
    var symbol: String

    static let thinking = WorkingStatus(title: "Thinking", symbol: "sparkles")
    static let writing = WorkingStatus(title: "Writing answer", symbol: "pencil")
    static let maxDetailLength = 36

    private enum Detail { case none, whole, afterAction }

    /// Tool names are the strings steps report through `ToolTrace`. Tools that report `"<action> <detail>"`
    /// drop the action word; tools whose argument is private text (mail, clipboard, typed text) show none.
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
        case "computer", "computer_use", "act": ("Using your Mac", "cursorarrow.rays", .whole)
        case "type_text", "decide": ("Using your Mac", "cursorarrow.rays", .none)
        case "observe", "screen_context": ("Reviewing your screen", "eye", .whole)
        case "browser": ("Using the browser", "safari", .none)
        case "verify", "verify_task", "verify_browser": ("Checking the result", "checkmark.circle", .none)
        case "delegate_task": ("Delegating", "person.2", .whole)
        case "read_skill": ("Reading a skill", "book", .whole)
        case "find_mcp_tools", "call_mcp_tool": ("Calling a tool", "puzzlepiece.extension", .whole)
        case _ where name.hasPrefix("mcp_"): ("Calling a tool", "puzzlepiece.extension", .whole)
        default: ("Working", "sparkles", .none)
        }
        let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let text = switch detail {
        case .none: ""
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
