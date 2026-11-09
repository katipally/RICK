import Foundation
import FoundationModels
import RChat
import RHome
import RSandbox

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
    /// Where `memory` keeps facts; without one that tool is not offered.
    public var memory: MemoryStore?
    /// What the `timeline` tool reads; without one that tool is not offered.
    public var timeline: (any TimelineSearching)?
    /// Whether Time Travel is on; while it is off `timeline` answers that it is.
    public var timelineEnabled: @Sendable () async -> Bool = { true }
    /// Whether a stored frame's text and picture may be handed to a model; `timeline` withholds a frame this refuses. Closed until set.
    public var frameAllowed: @Sendable (TimelineFrame) async -> Bool = { _ in false }
    /// Which stored rows the `timeline` tool's search, activity and around actions may show; they leave out what this refuses. Closed until set.
    public var timelineVisible: @Sendable () async -> TimelineVisibility = { { _, _, _ in false } }
    /// Who reads the timeline and meeting tools' results when the turn can leave this Mac, for example "OpenAI’s model"; those reads then ask every time. Nil on the Mac.
    public var timelineSendsTo: String?
    /// What `meeting_search` reads; without one that tool is not offered.
    public var meetings: (any MeetingSearching)?
    /// Whether Meetings is on; while it is off `meeting_search` answers that it is.
    public var meetingsEnabled: @Sendable () async -> Bool = { true }
    /// What `chat_search` reads; without one that tool is not offered.
    public var chats: (any ChatSearching)?
    /// The conversation this turn belongs to, which `chat_search` leaves out.
    public var currentChat: String?
    /// What the `brief` tool gathers; without one that tool is not offered.
    public var brief: BriefBuilder?
    /// Minutes after midnight from which the `brief` tool's "now" is the evening brief.
    public var briefEveningMinute = 18 * 60
    /// Whether `brief` was built without screen history and meetings because the turn leaves this Mac.
    public var briefWithheld = false
    /// The Chrome window the `browse` tool drives; without one that tool is not offered.
    public var browser: ChromiumBrowser?
    /// Where changes are kept so they can be undone; without one every write asks first.
    public var undo: UndoJournal?
    /// Whether the `files` tool also searches the words inside files.
    public var searchInsideFiles: @Sendable () async -> Bool = { true }
    /// Cancels something the `schedule` tool added, by id, and returns its title; nil when it is already gone. Undoing a schedule calls it.
    public var cancelScheduled: (@Sendable (String) async throws -> String?)?
    /// The throwaway VMs the `sandbox` tool starts; without one that tool is not offered.
    public var sandbox: SandboxManager?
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
    /// One tool per domain, built for a single chat turn.
    /// A `readOnly` turn keeps every tool's reads and refuses its changes. `userWords` is the user's latest message. `taskID` and `caller` tag every audit row of the turn. `askReads` is for calls that do not come from the person's chat.
    public static func make(_ system: ToolSystem, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat", askReads: Bool = false) -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller, askReads: askReads)
        let paths = FilePaths(home: system.home, protected: system.protectedFolders, userWords: userWords)
        let script = AppleScript(process: system.process)
        return [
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
        ] + (system.browser.map { [BrowseTool(gate: gate, browser: $0)] } ?? []) + (system.memory.map { [MemoryTool(gate: gate, store: $0, userWords: userWords)] } ?? [])
            + (system.timeline.map { [TimelineTool(gate: gate, timeline: $0, enabled: system.timelineEnabled, calendar: system.calendar, now: system.now, sendsTo: system.timelineSendsTo, visible: system.timelineVisible, allowed: system.frameAllowed)] } ?? [])
            + (system.meetings.map { [MeetingSearchTool(gate: gate, meetings: $0, enabled: system.meetingsEnabled, calendar: system.calendar, now: system.now, sendsTo: system.timelineSendsTo)] } ?? [])
            + (system.chats.map { [ChatSearchTool(gate: gate, chats: $0, calendar: system.calendar, now: system.now, current: system.currentChat)] } ?? [])
            + (system.brief.map { [BriefTool(gate: gate, builder: $0, calendar: system.calendar, now: system.now, eveningMinute: system.briefEveningMinute, withheld: system.briefWithheld, sendsTo: system.timelineSendsTo)] } ?? [])
            + (system.sandbox.map { [SandboxTool(gate: gate, manager: $0, process: system.process)] } ?? [])
    }

    /// `card`, built for one turn. It is kept out of `make` so a small window defers it with the other rarely used tools,
    /// and it is never asked about: a card only shows something, and a press on it comes back as the user's own message.
    public static func cards(sources: CardSources? = nil, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, taskID: taskID, caller: caller)
        let board = WidgetBoard(trace: trace, sources: sources, taskID: taskID, userWords: userWords)
        return [CardTool(gate: gate, board: board)]
    }

    public static let capabilityLine = "Tools reach Calendar, Reminders, Contacts, files, shell, web, a Chrome window (browse), clipboard, apps, Shortcuts, Mail and Messages. Rick can also see and control any Mac app through computer (it works in the background first and uses the real mouse and keyboard only when needed): for anything inside an app's own UI (menus, buttons, fields, toggles, formatting), use computer, not shell, osascript or System Events workarounds; shell is for real shell work. Reads run directly; changes ask the user, and a denied action is never retried."

    public static func nowLine(now: Date, calendar: Calendar) -> String {
        "Now: \(calendar.compact(now)) \(calendar.timeZone.identifier)."
    }
}
