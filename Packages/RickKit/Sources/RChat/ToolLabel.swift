import Foundation

/// The friendly present-participle line for a tool step, shared by the Mac's status pill and the steps the phone shows. Tools whose argument is private text (mail, messages, contacts, clipboard) show none.
public enum ToolLabel {
    public static let maxDetailLength = 36

    private enum Detail { case none, whole, afterAction }

    /// `appName` turns a bundle id into the name Finder shows; the default leaves it as given, for a platform with no Finder.
    public static func title(name: String, argument: String, appName: (String) -> String = { $0 }) -> String {
        if DriverToolNames.all.contains(name) { return DriverActivity.line(name, [:]) }
        let (base, detail): (String, Detail) = switch name {
        case "shell": (String(localized: "Running a command", bundle: .module), .afterAction)
        case "files": (String(localized: "Working with files", bundle: .module), .afterAction)
        case "web": (argument.hasPrefix("fetch") ? String(localized: "Reading a page", bundle: .module) : String(localized: "Searching the web", bundle: .module), .afterAction)
        case "calendar": (String(localized: "Checking your calendar", bundle: .module), .afterAction)
        case "reminders": (String(localized: "Checking reminders", bundle: .module), .afterAction)
        case "apps": (String(localized: "Checking your apps", bundle: .module), .afterAction)
        case "app": (appCommand(argument, appName: appName), .none)
        case "shortcuts": (String(localized: "Running a shortcut", bundle: .module), .afterAction)
        case "system": (String(localized: "Changing a Mac setting", bundle: .module), .none)
        case "automation": (String(localized: "Running an automation", bundle: .module), .afterAction)
        case "mail": (String(localized: "Working with mail", bundle: .module), .none)
        case "messages": (String(localized: "Working with messages", bundle: .module), .none)
        case "contacts": (String(localized: "Looking up contacts", bundle: .module), .none)
        case "clipboard": (String(localized: "Using the clipboard", bundle: .module), .none)
        case "notify": (String(localized: "Sending a notification", bundle: .module), .none)
        case "browse": (String(localized: "Using Chrome", bundle: .module), .none)
        case "schedule": (String(localized: "Scheduling", bundle: .module), .none)
        case "task": (argument.hasPrefix("start") ? String(localized: "Handing off a task", bundle: .module) : String(localized: "Working with a task", bundle: .module), .none)
        case "card": (String(localized: "Making a card", bundle: .module), .none)
        case "generate_image": (String(localized: "Making a picture", bundle: .module), .none)
        case "update_plan": (String(localized: "Planning", bundle: .module), .none)
        case "board": (argument.hasPrefix("clear") ? String(localized: "Clearing your screen", bundle: .module) : String(localized: "Showing a card", bundle: .module), .none)
        case "desktop_worker": (String(localized: "Delegating", bundle: .module), .whole)
        case "memory": (argument.hasPrefix("save") || argument.hasPrefix("profile") ? String(localized: "Remembering", bundle: .module) : argument.hasPrefix("delete") ? String(localized: "Forgetting", bundle: .module) : String(localized: "Recalling", bundle: .module), .none)
        case "meeting_search": (String(localized: "Searching your meetings", bundle: .module), .none)
        case "chat_search": (String(localized: "Searching your past chats", bundle: .module), .none)
        case "brief": (String(localized: "Gathering your day", bundle: .module), .none)
        case "read_skill": (String(localized: "Reading a skill", bundle: .module), .whole)
        case _ where name.hasPrefix("mcp_"): (String(localized: "Calling a tool", bundle: .module), .whole)
        default: (String(localized: "Working", bundle: .module), .none)
        }
        let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let title = byAction(name, line.prefix { $0 != " " }) ?? base
        let text = switch detail {
        case .none: ""
        case .whole: line
        case .afterAction: line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        }
        guard !text.isEmpty else { return title }
        return String(localized: "\(title): \(clipped(text))", bundle: .module, comment: "Working status: what Rick is doing, then its detail")
    }

    private static func clipped(_ text: String) -> String { text.count > maxDetailLength ? String(text.prefix(maxDetailLength - 1)) + "…" : text }

    /// The title for tools whose action changes what Rick is doing; nil keeps the tool's own. `action` is the first word the tool reports.
    private static func byAction(_ name: String, _ action: Substring) -> String? {
        switch (name, action) {
        case ("calendar", "create"): String(localized: "Adding an event", bundle: .module)
        case ("calendar", "update"): String(localized: "Updating an event", bundle: .module)
        case ("calendar", "delete"): String(localized: "Removing an event", bundle: .module)
        case ("reminders", "create"): String(localized: "Adding reminders", bundle: .module)
        case ("reminders", "update"): String(localized: "Updating a reminder", bundle: .module)
        case ("reminders", "delete"): String(localized: "Removing a reminder", bundle: .module)
        case ("files", "read"): String(localized: "Reading a file", bundle: .module)
        case ("files", "write"), ("files", "patch"): String(localized: "Editing a file", bundle: .module)
        case ("files", "search"), ("files", "list"): String(localized: "Looking for files", bundle: .module)
        case ("files", "move"): String(localized: "Moving a file", bundle: .module)
        case ("files", "trash"): String(localized: "Trashing a file", bundle: .module)
        case ("mail", "inbox"), ("mail", "read"): String(localized: "Reading mail", bundle: .module)
        case ("mail", "send"): String(localized: "Sending mail", bundle: .module)
        case ("mail", "reply"), ("mail", "forward"), ("mail", "draft"): String(localized: "Writing mail", bundle: .module)
        default: nil
        }
    }

    /// The `app` tool reports `list`, `help <app>`, `connect <app>`, `discover <words>` or `run <app> <command>`, where a command is one word and an app may be several.
    private static func appCommand(_ argument: String, appName: (String) -> String) -> String {
        let words = (argument.split(whereSeparator: \.isNewline).first ?? "").split(separator: " ")
        let action = words.first.map(String.init) ?? ""
        let app = clipped(appName(words.dropFirst().dropLast(action == "run" ? 1 : 0).joined(separator: " ")))
        return switch action {
        case "run" where !app.isEmpty: String(localized: "Running a \(app) command", bundle: .module)
        case "help", "connect": app.isEmpty ? String(localized: "Using an app", bundle: .module) : String(localized: "Using \(app)", bundle: .module)
        case "discover": String(localized: "Finding apps", bundle: .module)
        case "list": String(localized: "Checking your apps", bundle: .module)
        default: String(localized: "Using an app", bundle: .module)
        }
    }
}
