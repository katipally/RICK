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

    /// The app a read or launch line starts with: a bundle id by its name, otherwise the longest running app's name the text begins with, so words after it, such as a search, stay out.
    private static func leadingApp(of text: String) -> String {
        let word = text.prefix { $0 != " " }
        if word.contains(".") { return displayName(ofApp: String(word)) }
        return NSWorkspace.shared.runningApplications.compactMap(\.localizedName).filter { text == $0 || text.hasPrefix($0 + " ") }.max { $0.count < $1.count } ?? text
    }

    /// The operation and the app, plus the label of a clicked control. Typed text, set values and menu paths are never shown, so the app is read from what is left once quoted text is removed.
    private static func operation(of line: String) -> String {
        let verb = line.split(separator: " ").first.map { $0.lowercased() } ?? ""
        let bare = line.replacingOccurrences(of: "\"[^\"]*(?:\"|$)", with: "", options: .regularExpression)
        let shown = bare.range(of: " in ", options: .backwards).map { clipped(displayName(ofApp: bare[$0.upperBound...].trimmingCharacters(in: .whitespaces))) } ?? ""
        let named = !shown.isEmpty
        if let window = bare.range(of: " the window of ") {
            let app = clipped(displayName(ofApp: bare[window.upperBound...].trimmingCharacters(in: .whitespaces)))
            return app.isEmpty ? String(localized: "Adjusting a window") : String(localized: "Adjusting a window in \(app)")
        }
        var target: String { clipped(leadingApp(of: line.dropFirst(verb.count).trimmingCharacters(in: .whitespaces))) }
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
        case "hover": return named ? String(localized: "Pointing in \(shown)") : String(localized: "Pointing")
        case "open", "launch": return target.isEmpty ? String(localized: "Opening an app") : String(localized: "Opening \(target)")
        case "quit": return target.isEmpty ? String(localized: "Quitting an app") : String(localized: "Quitting \(target)")
        case "windows", "get_window_state", "zoom": return target.isEmpty ? String(localized: "Reading a window") : String(localized: "Reading \(target)")
        case "apps": return String(localized: "Checking your apps")
        case "wait": return String(localized: "Waiting")
        case "replay": return String(localized: "Replaying a skill")
        default: return String(localized: "Using your Mac")
        }
    }

    /// The title for tools whose action changes what Rick is doing; nil keeps the tool's own. `action` is the first word the tool reports.
    private static func byAction(_ name: String, _ action: Substring) -> String? {
        switch (name, action) {
        case ("calendar", "create"): String(localized: "Adding an event")
        case ("calendar", "update"): String(localized: "Updating an event")
        case ("calendar", "delete"): String(localized: "Removing an event")
        case ("reminders", "create"): String(localized: "Adding reminders")
        case ("reminders", "update"): String(localized: "Updating a reminder")
        case ("reminders", "delete"): String(localized: "Removing a reminder")
        case ("files", "read"): String(localized: "Reading a file")
        case ("files", "write"), ("files", "patch"): String(localized: "Editing a file")
        case ("files", "search"), ("files", "list"): String(localized: "Looking for files")
        case ("files", "move"): String(localized: "Moving a file")
        case ("files", "trash"): String(localized: "Trashing a file")
        case ("mail", "inbox"), ("mail", "read"): String(localized: "Reading mail")
        case ("mail", "send"): String(localized: "Sending mail")
        case ("mail", "reply"), ("mail", "forward"), ("mail", "draft"): String(localized: "Writing mail")
        default: nil
        }
    }

    /// The `app` tool reports `list`, `help <app>`, `connect <app>`, `discover <words>` or `run <app> <command>`, where a command is one word and an app may be several.
    private static func appCommand(_ argument: String) -> String {
        let words = (argument.split(whereSeparator: \.isNewline).first ?? "").split(separator: " ")
        let action = words.first.map(String.init) ?? ""
        let app = clipped(displayName(ofApp: words.dropFirst().dropLast(action == "run" ? 1 : 0).joined(separator: " ")))
        return switch action {
        case "run" where !app.isEmpty: String(localized: "Running a \(app) command")
        case "help", "connect": app.isEmpty ? String(localized: "Using an app") : String(localized: "Using \(app)")
        case "discover": String(localized: "Finding apps")
        case "list": String(localized: "Checking your apps")
        default: String(localized: "Using an app")
        }
    }

    /// Tool names are the strings steps report through `ToolTrace`. Tools that report `"<action> <detail>"`
    /// drop the action word; tools whose argument is private text (mail, clipboard) show none, and Mac actions show the operation, the app and a clicked control's label.
    static func tool(_ name: String, argument: String) -> WorkingStatus {
        let (base, detail): (String, Detail) = switch name {
        case "shell": (String(localized: "Running a command"), .afterAction)
        case "files": (String(localized: "Working with files"), .afterAction)
        case "web": (argument.hasPrefix("fetch") ? String(localized: "Reading a page") : String(localized: "Searching the web"), .afterAction)
        case "calendar": (String(localized: "Checking your calendar"), .afterAction)
        case "reminders": (String(localized: "Checking reminders"), .afterAction)
        case "apps": (String(localized: "Checking your apps"), .afterAction)
        case "app": (appCommand(argument), .none)
        case "shortcuts": (String(localized: "Running a shortcut"), .afterAction)
        case "system": (String(localized: "Changing a Mac setting"), .none)
        case "automation": (String(localized: "Running an automation"), .afterAction)
        case "mail": (String(localized: "Working with mail"), .none)
        case "messages": (String(localized: "Working with messages"), .none)
        case "contacts": (String(localized: "Looking up contacts"), .none)
        case "clipboard": (String(localized: "Using the clipboard"), .none)
        case "notify": (String(localized: "Sending a notification"), .none)
        case "act": (String(localized: "Using your Mac"), .operation)
        case "verify_state": (String(localized: "Checking the result"), .none)
        case _ where CuaToolNames.observation.contains(name): (String(localized: "Reviewing your screen"), .none)
        case _ where CuaToolNames.acting.contains(name): (String(localized: "Using your Mac"), .none)
        case "decide": (String(localized: "Using your Mac"), .none)
        case "observe": (String(localized: "Reviewing your screen"), .operation)
        case "screen_context": (String(localized: "Reviewing your screen"), .whole)
        case "window_dom": (String(localized: "Using the browser"), .none)
        case "browse": (String(localized: "Using Chrome"), .none)
        case "schedule": (String(localized: "Scheduling"), .none)
        case "task": (argument.hasPrefix("start") ? String(localized: "Handing off a task") : String(localized: "Working with a task"), .none)
        case "card": (String(localized: "Making a card"), .none)
        case "generate_image": (String(localized: "Making a picture"), .none)
        case "update_plan": (String(localized: "Planning"), .none)
        case "board": (argument.hasPrefix("clear") ? String(localized: "Clearing your screen") : String(localized: "Marking your screen"), .none)
        case "verify", "verify_task", "verify_window_dom": (String(localized: "Checking the result"), .none)
        case "desktop_worker": (String(localized: "Delegating"), .whole)
        case "memory": (argument.hasPrefix("save") || argument.hasPrefix("profile") ? String(localized: "Remembering") : argument.hasPrefix("delete") ? String(localized: "Forgetting") : String(localized: "Recalling"), .none)
        case "meeting_search": (String(localized: "Searching your meetings"), .none)
        case "chat_search": (String(localized: "Searching your past chats"), .none)
        case "brief": (String(localized: "Gathering your day"), .none)
        case "read_skill": (String(localized: "Reading a skill"), .whole)
        case _ where name.hasPrefix("mcp_"): (String(localized: "Calling a tool"), .whole)
        default: (String(localized: "Working"), .none)
        }
        let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let title = byAction(name, line.prefix { $0 != " " }) ?? base
        let onMac = CuaToolNames.all.contains(name) || ["act", "observe", "window_dom"].contains(name)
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
    /// `nil` means the event does not change what Rick is doing. Text is not here: whether it is the reply depends on the round, which `StatusFeed` tracks.
    init?(_ event: RickEvent) {
        switch event {
        case .turnStarted, .thinkingSnapshot: self = .thinking
        case .toolStarted(let name, _, _, let argument): self = .tool(name, argument: argument ?? "")
        default: return nil
        }
    }
}

/// What the pill says as one turn's events arrive. A turn is rounds of model text, each ending in tool calls or in the reply, and a round that ends in tools was only narration.
struct StatusFeed {
    /// Long enough to read a line of three or four words, short enough that a turn of quick tool calls is not left behind.
    static let minimumShown = Duration.milliseconds(700)
    /// Narration before a tool call runs a sentence or two; text past this in one round is taken as the reply.
    static let replyLength = 120

    private(set) var shown: WorkingStatus?
    var hold = Self.minimumShown
    private var shownSince = ContinuousClock.now
    private var wanted: WorkingStatus?
    private var running = Set<String>()
    private var textLength = 0
    private var roundStart = 0

    /// The opening Thinking is a placeholder, so it counts as already held and the first real status replaces it at once.
    mutating func begin(at now: ContinuousClock.Instant) {
        (shown, shownSince, wanted, running, textLength, roundStart) = (WorkingStatus.thinking, now - hold, nil, [], 0, 0)
    }

    /// Folds one event in. The result is how long the shown status must stay before `settle` can show a waiting one, nil when nothing waits. O(1) per event.
    mutating func apply(_ event: RickEvent, at now: ContinuousClock.Instant) -> Duration? {
        switch event {
        case .textSnapshot(let text):
            textLength = text.utf8.count
            roundStart = min(roundStart, textLength)
            if running.isEmpty, textLength - roundStart >= Self.replyLength { wanted = .writing }
        case .toolStarted(_, _, let id, _):
            running.insert(id ?? "")
            roundStart = textLength
            wanted = WorkingStatus(event)
        case .toolFinished(_, let id, _, _, _):
            running.remove(id ?? "")
            if running.isEmpty { wanted = .thinking }
        case .thinkingSnapshot:
            if running.isEmpty, shown != WorkingStatus.writing, wanted != WorkingStatus.writing { wanted = .thinking }
        default:
            wanted = WorkingStatus(event) ?? wanted
        }
        return settle(at: now)
    }

    /// Shows the waiting status once the shown one has had `hold`, and drops one that is already shown, so the same line is never announced twice.
    mutating func settle(at now: ContinuousClock.Instant) -> Duration? {
        guard let next = wanted else { return nil }
        if next == shown { wanted = nil; return nil }
        let remaining = hold - (now - shownSince)
        guard remaining <= .zero else { return remaining }
        (shown, shownSince, wanted) = (next, now, nil)
        return nil
    }
}
