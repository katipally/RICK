import AppKit
import RChat
import os

/// What Rick is doing right now, as a short title.
struct WorkingStatus: Equatable {
    var title: String
    /// Rick is working in an app, so the pill adds whose input it uses and how to take over.
    var onMac = false

    static var thinking: WorkingStatus { WorkingStatus(title: String(localized: "Thinking", comment: "Working status while the model reasons")) }
    static var writing: WorkingStatus { WorkingStatus(title: String(localized: "Writing answer", comment: "Working status while the answer streams")) }
    static let maxDetailLength = 36

    private enum Detail { case none, whole, afterAction, operation }

    private static let appNames = OSAllocatedUnfairLock(initialState: [String: String]())

    /// The name Finder shows for a bundle id such as `com.google.Chrome`; anything else, a name already, comes back unchanged. One lookup per id, O(1) after.
    static func displayName(ofApp app: String) -> String {
        guard app.contains("."), !app.contains(" ") else { return app }
        if let known = appNames.withLock({ $0[app] }) { return known }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app).map { FileManager.default.displayName(atPath: $0.path) } ?? app
        appNames.withLock { $0[app] = name }
        return name
    }

    /// `text` with each bundle id that names an installed app swapped for the app's name. O(length of text), plus one lookup per new id.
    static func namingApps(in text: String) -> String {
        text.replacing(/\b[A-Za-z][\w-]*(?:\.[\w-]+){2,}\b/) { displayName(ofApp: String($0.output)) }
    }

    private static func clipped(_ text: String) -> String { text.count > maxDetailLength ? String(text.prefix(maxDetailLength - 1)) + "…" : text }

    /// The operation and the app, plus the label of a clicked control. Typed text, set values and menu paths are never shown, so the app is read from what is left once quoted text is removed.
    private static func operation(of line: String) -> String {
        let verb = line.split(separator: " ").first.map { $0.lowercased() } ?? ""
        let bare = line.replacingOccurrences(of: "\"[^\"]*(?:\"|$)", with: "", options: .regularExpression)
        let shown = bare.range(of: " in ", options: .backwards).map { clipped(displayName(ofApp: bare[$0.upperBound...].trimmingCharacters(in: .whitespaces))) } ?? ""
        let named = !shown.isEmpty
        switch verb {
        case "click":
            let label = line.firstMatch(of: /"([^"]+)"/).map { clipped(String($0.1)) }
            return switch (label, named) {
            case (let label?, true): String(localized: "Clicking \(label) in \(shown)")
            case (let label?, false): String(localized: "Clicking \(label)")
            case (nil, true): String(localized: "Clicking a control in \(shown)")
            case (nil, false): String(localized: "Clicking a control")
            }
        case "type": return named ? String(localized: "Typing in \(shown)") : String(localized: "Typing")
        case "set": return named ? String(localized: "Setting a value in \(shown)") : String(localized: "Setting a value")
        case "drag": return named ? String(localized: "Dragging in \(shown)") : String(localized: "Dragging")
        case "press": return named ? String(localized: "Pressing a key in \(shown)") : String(localized: "Pressing a key")
        case "scroll": return named ? String(localized: "Scrolling in \(shown)") : String(localized: "Scrolling")
        case "choose": return named ? String(localized: "Choosing a menu item in \(shown)") : String(localized: "Choosing a menu item")
        case "open", "launch": return named ? String(localized: "Opening an app in \(shown)") : String(localized: "Opening an app")
        default: return String(localized: "Using your Mac")
        }
    }

    /// Tool names are the strings steps report through `ToolTrace`. Tools that report `"<action> <detail>"`
    /// drop the action word; tools whose argument is private text (mail, clipboard) show none, and Mac actions show the operation, the app and a clicked control's label.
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
        case "browse": (String(localized: "Using Chrome"), .none)
        case "schedule": (String(localized: "Scheduling"), .none)
        case "task": (argument.hasPrefix("start") ? String(localized: "Handing off a task") : String(localized: "Working with a task"), .none)
        case "card": (String(localized: "Making a card"), .none)
        case "update_plan": (String(localized: "Planning"), .none)
        case "board": (argument.hasPrefix("clear") ? String(localized: "Clearing your screen") : String(localized: "Marking your screen"), .none)
        case "verify", "verify_task", "verify_window_dom": (String(localized: "Checking the result"), .none)
        case "desktop_worker": (String(localized: "Delegating"), .whole)
        case "sandbox": (String(localized: "Working in the sandbox"), .afterAction)
        case "memory": (argument.hasPrefix("save") ? String(localized: "Remembering") : argument.hasPrefix("delete") ? String(localized: "Forgetting") : String(localized: "Recalling"), .none)
        case "timeline": (argument.hasPrefix("frame") ? String(localized: "Looking at a past screen") : argument.hasPrefix("activity") ? String(localized: "Totaling your screen time") : argument.hasPrefix("around") ? String(localized: "Looking around a past moment") : String(localized: "Searching your timeline"), .none)
        case "meeting_search": (String(localized: "Searching your meetings"), .none)
        case "chat_search": (String(localized: "Searching your past chats"), .none)
        case "brief": (String(localized: "Gathering your day"), .none)
        case "find_tools": (String(localized: "Looking for a tool"), .none)
        case "read_skill": (String(localized: "Reading a skill"), .whole)
        case "find_mcp_tools", "call_mcp_tool": (String(localized: "Calling a tool"), .whole)
        case _ where name.hasPrefix("mcp_"): (String(localized: "Calling a tool"), .whole)
        default: (String(localized: "Working"), .none)
        }
        let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let onMac = ["computer", "act", "observe", "window_dom"].contains(name)
        if detail == .operation { return WorkingStatus(title: operation(of: line), onMac: onMac) }
        let text = switch detail {
        case .none, .operation: ""
        case .whole: line
        case .afterAction: line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        }
        guard !text.isEmpty else { return WorkingStatus(title: title, onMac: onMac) }
        let shown = text.count > maxDetailLength ? String(text.prefix(maxDetailLength - 1)) + "…" : text
        return WorkingStatus(title: String(localized: "\(title): \(shown)", comment: "Working status: what Rick is doing, then its detail"), onMac: onMac)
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
