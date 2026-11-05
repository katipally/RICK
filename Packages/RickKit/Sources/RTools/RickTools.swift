import Foundation
import FoundationModels
import RChat
import RHome

/// Everything the tools reach outside the process through. Tests replace the pieces they need.
public struct ToolSystem: Sendable {
    public var process: any ProcessRunning = LiveProcessRunner()
    public var fetcher: any Fetching = LiveFetcher()
    public var search = WebSearch()
    public var pasteboard: any Pasteboarding = LivePasteboard()
    public var workspace: any Workspacing = LiveWorkspace()
    public var notifier: any Notifying = LiveNotifier()
    public var events: any EventStoring = LiveEventStore()
    public var contacts: any ContactSearching = LiveContacts.shared
    public var calendar: Calendar = .autoupdatingCurrent
    public var now: @Sendable () -> Date = { Date() }
    public var home: URL = FileManager.default.homeDirectoryForCurrentUser
    /// Folders the tools may read but never change.
    public var protectedFolders: [URL] = []
    public var scratch: URL = FileManager.default.temporaryDirectory
    public var ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    /// Where `remember`, `recall` and `forget` keep facts; without one those tools are not offered.
    public var memory: MemoryStore?
    /// The Chrome window the `browse` tool drives; without one that tool is not offered.
    public var browser: ChromiumBrowser?
    /// Where changes are kept so they can be undone; without one every write asks first.
    public var undo: UndoJournal?
    /// Whether the `files` tool also searches the words inside files.
    public var searchInsideFiles: @Sendable () async -> Bool = { true }
    /// Whether shell commands run under `ShellSandbox`.
    public var shellSandbox: @Sendable () async -> Bool = { false }

    public init() {}

    public static func live(rickHome: RickHome, searchInsideFiles: @escaping @Sendable () async -> Bool = { true }, shellSandbox: @escaping @Sendable () async -> Bool = { false }, useRealProfile: @escaping @Sendable () async -> Bool = { false }, allowedBrowsers: @escaping @Sendable () async -> Set<String>? = { nil },
                            agreeToDownload: (@Sendable (String) async throws -> Void)? = nil) -> ToolSystem {
        var system = ToolSystem()
        system.protectedFolders = [rickHome.root]
        system.memory = MemoryStore(directory: rickHome.memory)
        system.browser = ChromiumBrowser(root: rickHome.browser, wantsRealProfile: useRealProfile, allowedBrowsers: allowedBrowsers, agreeToDownload: agreeToDownload)
        system.undo = UndoJournal(directory: rickHome.undo)
        system.searchInsideFiles = searchInsideFiles
        system.shellSandbox = {
            guard await shellSandbox() else { return false }
            guard ShellSandbox.isAvailable else { RickLog.error("Shell sandbox is on but \(ShellSandbox.executable) is missing, so commands run unconfined."); return false }
            return true
        }
        return system
    }
}

public enum RickTools {
    /// Tools whose every call changes something outside Rick, so a read-only turn has no use for them.
    static let readOnlyOmitted: Set<String> = ["shell", "notify", "remember", "forget"]

    /// One tool per domain, built for a single chat turn.
    /// A `readOnly` turn keeps every tool's reads and refuses its changes. `userWords` is the user's latest message. `taskID` and `caller` tag every audit row of the turn. `askReads` is for calls that do not come from the person's chat.
    public static func make(_ system: ToolSystem, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat", askReads: Bool = false) -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller, askReads: askReads)
        let paths = FilePaths(home: system.home, protected: system.protectedFolders, userWords: userWords)
        let script = AppleScript(process: system.process)
        let tools: [any Tool] = [
            CalendarTool(gate: gate, store: system.events, calendar: system.calendar, now: system.now),
            RemindersTool(gate: gate, store: system.events, calendar: system.calendar, now: system.now),
            ContactsTool(gate: gate, store: system.contacts),
            FilesTool(gate: gate, paths: paths, process: system.process, workspace: system.workspace, searchInside: system.searchInsideFiles),
            ShellTool(gate: gate, paths: paths, process: system.process, sandbox: system.shellSandbox, scratch: system.scratch),
            WebTool(gate: gate, fetcher: system.fetcher, searcher: system.search),
            ClipboardTool(gate: gate, pasteboard: system.pasteboard),
            NotifyTool(gate: gate, notifier: system.notifier),
            AppsTool(gate: gate, workspace: system.workspace, paths: paths, ownPID: system.ownPID),
            ShortcutsTool(gate: gate, process: system.process, scratch: system.scratch),
            MailTool(gate: gate, script: script),
            MessagesTool(gate: gate, script: script)
        ] + (system.browser.map { [BrowseTool(gate: gate, browser: $0)] } ?? []) + (system.memory.map { [RememberTool(gate: gate, store: $0, userWords: userWords), RecallTool(gate: gate, store: $0), ForgetTool(gate: gate, store: $0)] } ?? [])
        return tools.filter { !(readOnly && readOnlyOmitted.contains($0.name)) }
    }

    /// `render_ui` and `update_ui`, built for one turn. They are kept out of `make` so a small window defers them with the other rarely used tools,
    /// and they are never asked about: a card only shows something, and a press on it comes back as the user's own message.
    public static func cards(sources: CardSources? = nil, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, taskID: taskID, caller: caller)
        let board = WidgetBoard(trace: trace, sources: sources, taskID: taskID, userWords: userWords)
        return [RenderUITool(gate: gate, board: board), UpdateUITool(gate: gate, board: board)]
    }

    public static let capabilityLine = "Tools reach Calendar, Reminders, Contacts, files, shell, web, a Chrome window (browse), clipboard, apps, Shortcuts, Mail and Messages. Reads run directly; changes ask the user, and a denied action is never retried."

    public static func nowLine(now: Date, calendar: Calendar) -> String {
        "Now: \(calendar.compact(now)) \(calendar.timeZone.identifier)."
    }
}
