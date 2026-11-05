import RChat

/// What Rick is doing right now, as a short title.
struct WorkingStatus: Equatable {
    var title: String

    static var thinking: WorkingStatus { WorkingStatus(title: String(localized: "Thinking", comment: "Working status while the model reasons")) }
    static var writing: WorkingStatus { WorkingStatus(title: String(localized: "Writing answer", comment: "Working status while the answer streams")) }
    static let maxDetailLength = 36

    private enum Detail { case none, whole, afterAction, operation }

    /// Only the operation and the app. A step's target can name what was typed, so it is never shown.
    private static func operation(of line: String) -> String {
        let verb = line.split(separator: " ").first.map { $0.lowercased() } ?? ""
        let parts = line.replacingOccurrences(of: "“[^”]*(?:”|$)", with: "", options: .regularExpression).components(separatedBy: " · ")
        let app = parts.count == 2 ? parts[1] : ""
        let shown = app.count > maxDetailLength ? String(app.prefix(maxDetailLength - 1)) + "…" : app
        let named = !shown.isEmpty
        switch verb {
        case "type", "replace": return named ? String(localized: "Typing in \(shown)") : String(localized: "Typing")
        case "press": return named ? String(localized: "Pressing a control in \(shown)") : String(localized: "Pressing a control")
        case "focus": return named ? String(localized: "Focusing a control in \(shown)") : String(localized: "Focusing a control")
        case "scroll": return named ? String(localized: "Scrolling in \(shown)") : String(localized: "Scrolling")
        case "choose": return named ? String(localized: "Choosing a menu item in \(shown)") : String(localized: "Choosing a menu item")
        case "send": return named ? String(localized: "Sending a shortcut in \(shown)") : String(localized: "Sending a shortcut")
        case "close": return named ? String(localized: "Closing a window in \(shown)") : String(localized: "Closing a window")
        case "raise": return named ? String(localized: "Raising a window in \(shown)") : String(localized: "Raising a window")
        case "open": return named ? String(localized: "Opening an app in \(shown)") : String(localized: "Opening an app")
        default: return String(localized: "Using your Mac")
        }
    }

    /// Tool names are the strings steps report through `ToolTrace`. Tools that report `"<action> <detail>"`
    /// drop the action word; tools whose argument is private text (mail, clipboard) show none, and Mac actions show the operation and app only.
    static func tool(_ name: String, argument: String) -> WorkingStatus {
        let (title, detail): (String, Detail) = switch name {
        case "shell": (String(localized: "Running a command"), .afterAction)
        case "files": (String(localized: "Working with files"), .afterAction)
        case "web": (argument.hasPrefix("fetch") ? String(localized: "Reading a page") : String(localized: "Searching the web"), .afterAction)
        case "calendar": (String(localized: "Checking your calendar"), .afterAction)
        case "reminders": (String(localized: "Checking reminders"), .afterAction)
        case "apps": (String(localized: "Checking your apps"), .afterAction)
        case "shortcuts": (String(localized: "Running a shortcut"), .afterAction)
        case "mail": (String(localized: "Working with mail"), .none)
        case "messages": (String(localized: "Working with messages"), .none)
        case "contacts": (String(localized: "Looking up contacts"), .none)
        case "clipboard": (String(localized: "Using the clipboard"), .none)
        case "notify": (String(localized: "Sending a notification"), .none)
        case "computer", "act": (String(localized: "Using your Mac"), .operation)
        case "decide": (String(localized: "Using your Mac"), .none)
        case "observe", "screen_context": (String(localized: "Reviewing your screen"), .whole)
        case "window_dom": (String(localized: "Using the browser"), .none)
        case "update_plan": (String(localized: "Planning"), .none)
        case "board_draw": (String(localized: "Marking your screen"), .none)
        case "board_clear": (String(localized: "Clearing your screen"), .none)
        case "verify", "verify_task", "verify_window_dom": (String(localized: "Checking the result"), .none)
        case "desktop_worker": (String(localized: "Delegating"), .whole)
        case "remember": (String(localized: "Remembering"), .none)
        case "recall": (String(localized: "Recalling"), .none)
        case "forget": (String(localized: "Forgetting"), .none)
        case "find_tools": (String(localized: "Looking for a tool"), .none)
        case "read_skill": (String(localized: "Reading a skill"), .whole)
        case "find_mcp_tools", "call_mcp_tool": (String(localized: "Calling a tool"), .whole)
        case _ where name.hasPrefix("mcp_"): (String(localized: "Calling a tool"), .whole)
        default: (String(localized: "Working"), .none)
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
        return WorkingStatus(title: String(localized: "\(title): \(shown)", comment: "Working status: what Rick is doing, then its detail"))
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
