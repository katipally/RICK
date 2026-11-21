import AppKit
import RChat
import os

/// What Rick is doing right now, as a short title.
struct WorkingStatus: Equatable {
    var title: String
    /// Rick is working in an app, so the pill adds whose input it uses and how to take over.
    var onMac = false
    /// A tool step that has ended while its line stays up until the next step, the reply or the end of the turn; speech may take its place.
    var finished = false

    static var thinking: WorkingStatus { WorkingStatus(title: String(localized: "Thinking", comment: "Working status while the model reasons")) }
    static var replying: WorkingStatus { WorkingStatus(title: String(localized: "Replying", comment: "Working status while the reply streams")) }
    /// Rick being heard takes the pill over from a status that names no step in progress.
    var yieldsToSpeech: Bool { self == .thinking || self == .replying || finished }
    static let maxDetailLength = 36

    private enum Detail { case none, whole, afterAction }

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
    /// drop the action word; tools whose argument is private text (mail, clipboard) show none. A driver tool reports its own line, worded by `DriverActivity` as the cursor pill words it.
    static func tool(_ name: String, argument: String) -> WorkingStatus {
        if DriverToolNames.all.contains(name) {
            let line = argument.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return WorkingStatus(title: line.isEmpty ? DriverActivity.line(name, [:]) : namingApps(in: line), onMac: true)
        }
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
        case "browse": (String(localized: "Using Chrome"), .none)
        case "schedule": (String(localized: "Scheduling"), .none)
        case "task": (argument.hasPrefix("start") ? String(localized: "Handing off a task") : String(localized: "Working with a task"), .none)
        case "card": (String(localized: "Making a card"), .none)
        case "generate_image": (String(localized: "Making a picture"), .none)
        case "update_plan": (String(localized: "Planning"), .none)
        case "board": (argument.hasPrefix("clear") ? String(localized: "Clearing your screen") : String(localized: "Marking your screen"), .none)
        case "verify": (String(localized: "Checking the result"), .none)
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
        let text = switch detail {
        case .none: ""
        case .whole: line
        case .afterAction: line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        }
        guard !text.isEmpty else { return WorkingStatus(title: title) }
        let shown = text.count > maxDetailLength ? String(text.prefix(maxDetailLength - 1)) + "…" : text
        return WorkingStatus(title: String(localized: "\(title): \(shown)", comment: "Working status: what Rick is doing, then its detail"))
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
/// Once a step has run, its line stays up through narration and thinking until the next step starts or the reply streams.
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
    private var step: WorkingStatus?
    private var textLength = 0
    private var roundStart = 0

    /// The opening Thinking is a placeholder, so it counts as already held and the first real status replaces it at once.
    mutating func begin(at now: ContinuousClock.Instant) {
        (shown, shownSince, wanted, running, step, textLength, roundStart) = (WorkingStatus.thinking, now - hold, nil, [], nil, 0, 0)
    }

    /// Folds one event in. The result is how long the shown status must stay before `settle` can show a waiting one, nil when nothing waits. O(1) per event.
    mutating func apply(_ event: RickEvent, at now: ContinuousClock.Instant) -> Duration? {
        switch event {
        case .textSnapshot(let text):
            textLength = text.utf8.count
            roundStart = min(roundStart, textLength)
            if running.isEmpty, textLength - roundStart >= Self.replyLength { wanted = .replying }
        case .toolStarted(_, _, let id, _):
            running.insert(id ?? "")
            roundStart = textLength
            step = WorkingStatus(event)
            wanted = step
        case .toolFinished(_, let id, _, _, _):
            running.remove(id ?? "")
            if running.isEmpty, var ended = step { ended.finished = true; wanted = ended }
        case .thinkingSnapshot:
            if step == nil, shown != WorkingStatus.replying, wanted != WorkingStatus.replying { wanted = .thinking }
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
