import Foundation
import FoundationModels
import RBrowser
import RChat
import RComputer
import RHome
import RStore
import RToolsCore

/// Everything the tools reach outside the process through. Tests replace the pieces they need.
public struct ToolSystem: Sendable {
    public var process: any ProcessRunning = LiveProcessRunner()
    public var fetcher: any Fetching = LiveFetcher()
    public var search = WebSearch()
    /// Where `web search` goes, decided when a search runs: the selected model's provider, the person's search key, or neither with why. Set per turn.
    public var searchPath: @Sendable () async -> SearchPath = { .unavailable(reason: "This run has no model whose search Rick can use.") }
    public var pasteboard: any Pasteboarding = LivePasteboard()
    public var workspace: any Workspacing = LiveWorkspace()
    public var notifier: any Notifying = LiveNotifier()
    public var events: any EventStoring = EventKitStore.shared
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
    /// What `personal` reads; without one that tool is not offered.
    public var personal: (any PersonalSearching)?
    /// Which sources `personal` may use on this turn, by where the turn runs: the origins that are on and allowed, and those it must ask about each time off this Mac.
    public var personalAccess: @Sendable (_ leavesMac: Bool) async -> PersonalAccess = { _ in PersonalAccess() }
    /// Who reads `personal`'s results when the turn can leave this Mac; nil on the Mac.
    public var personalSendsTo: String?
    /// What `settings`, `models` and `connections` change; without one those tools are not offered.
    public var selfControl: (any SelfControlling)?
    /// What those tools can put back. One log for the app, so an id from an earlier turn still works.
    public let selfUndo = SelfUndoLog()
    /// What `chat_search` reads; without one that tool is not offered.
    public var chats: (any ChatSearching)?
    /// The conversation this turn belongs to, which `chat_search` leaves out.
    public var currentChat: String?
    /// What the `brief` tool gathers; without one that tool is not offered.
    public var brief: BriefBuilder?
    /// What Rick held back for the person; the `brief` tool lists it under "Rick noticed".
    public var heldForBrief: (@MainActor @Sendable () -> [Suggestion])?
    /// Drops what a brief showed from the held queue. Nil for a caller that is not the person's own chat, so a watch, task or helper reads the queue and leaves it.
    public var releaseHeldForBrief: (@MainActor @Sendable ([Suggestion]) -> Void)?
    /// Whether `brief` leaves out what Rick held back because the turn leaves this Mac.
    public var briefWithheld = false
    /// The Chrome window the `browse` tool drives; without one that tool is not offered.
    public var browser: ChromiumBrowser?
    /// Rick's own browser on WebKit, the default route for `browse`. Without one, or with the engine setting on Chrome, `browse` uses `browser`.
    public var webKit: WebKitBrowser?
    /// Bookmarks and history imported from another browser, which `browse` searches and opens by title; without it those actions find nothing.
    public var browserData: BrowserDataStore?
    /// The person's own Safari; `safari` is offered only while it is switched on ("Use my Safari").
    public var safari: SafariConnector?
    /// Which route `browse` opens on, asked at every `open`.
    public var browserEngine: @Sendable () async -> BrowserEngine = { .webKit }
    /// The link to the user's own browser. With it, `browse` uses that browser when its extension is connected and `extensionAllowed` names it, else `browser`.
    public var extensionBridge: ExtensionBridge?
    /// The extension browsers (by key) the user allows Rick to drive.
    public var extensionAllowed: @Sendable () async -> Set<String> = { [] }
    /// Puts the first use of the user's own browser to the user; throws when they decline.
    public var agreeToExtension: @Sendable (String) async throws -> Void = { _ in }
    /// Where changes are kept so they can be undone; without one every write asks first.
    public var undo: UndoJournal?
    /// Whether the `files` tool also searches the words inside files.
    public var searchInsideFiles: @Sendable () async -> Bool = { true }
    /// What `system` starts, lists and cancels timers through; without one the timer actions say they are unavailable.
    public var scheduler: (any Scheduling)?
    public var controls: any SystemControlling = LiveSystemControls()
    /// Cancels something the `schedule` tool added, by id, and returns its title; nil when it is already gone. Undoing a schedule calls it.
    public var cancelScheduled: (@Sendable (String) async throws -> String?)?
    /// Where `watch` keeps the person's watches; without one there is no `watch` tool.
    public var agenda: AgendaStore?
    /// Where a watch run's `watch_report` goes. Set only for a watch run, which gets that tool and not `watch`.
    public var watchReport: (@Sendable (WatchOutcome, String, String?) async -> Void)?
    /// Whether `watch` may check a file, which only the Mac can read.
    public var watchesFiles = true

    public init() {}

    /// Ends the browsing session on whichever browser it is in: the user's own or Rick's.
    public func closeBrowsers() async {
        guard let browser else { return }
        await RickTools.route(browser, self).close()
    }

    /// Rick's own browser, for `webKit`. Its cookies are kept in Rick's home so sign-ins last, and a page's navigations are judged by the turn's Sentinel check.
    @MainActor
    public static func webKitBrowser(rickHome: RickHome) -> WebKitBrowser {
        var options = WebKitOptions()
        options.cookieBackup = WebKitOptions.cookieBackup(in: rickHome)
        return WebKitBrowser(options: options, judge: { NavigationJudge.judge })
    }

    public static func live(rickHome: RickHome, searchInsideFiles: @escaping @Sendable () async -> Bool = { true }, useRealProfile: @escaping @Sendable () async -> Bool = { false }, allowedBrowsers: @escaping @Sendable () async -> Set<String>? = { nil },
                            agreeToDownload: (@Sendable (String) async throws -> Void)? = nil) -> ToolSystem {
        var system = ToolSystem()
        system.protectedFolders = [rickHome.root]
        system.memory = MemoryStore(directory: rickHome.memory)
        system.browser = ChromiumBrowser(root: rickHome.browser, wantsRealProfile: useRealProfile, allowedBrowsers: allowedBrowsers, agreeToDownload: agreeToDownload)
        system.extensionBridge = ExtensionBridge(directory: rickHome.extensionBridge)
        system.undo = UndoJournal(directory: rickHome.undo)
        system.searchInsideFiles = searchInsideFiles
        return system
    }
}

public enum RickTools {
    /// One tool per domain, built for a single chat turn.
    /// A watch run gets `watch_report` and neither `watch` nor `memory`: it reports what it found and changes nothing it would outlive.
    /// A `readOnly` turn keeps every tool's reads and refuses its changes. `userWords` is the user's latest message. `taskID` and `caller` tag every audit row of the turn. `askReads` is for calls that do not come from the person's chat.
    public static func make(_ system: ToolSystem, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat", askReads: Bool = false, memoryNamespace: String? = nil, agentFolder: URL? = nil) -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller, askReads: askReads)
        let paths = FilePaths(home: system.home, protected: system.protectedFolders, agentFolder: agentFolder, userWords: userWords, readable: results.spill.map { [$0.folder] } ?? [])
        let script = AppleScript(process: system.process)
        let watching = caller == TurnSource.watch.caller
        let watches: [any Tool] = watching ? system.watchReport.map { [WatchReportTool(report: $0)] } ?? []
            : system.agenda.map { [WatchTool(agenda: $0, gate: gate, now: system.now, zone: { system.calendar.timeZone }, allowsFiles: system.watchesFiles)] } ?? []
        return [
            CalendarTool(gate: gate, store: system.events, calendar: system.calendar, now: system.now),
            RemindersTool(gate: gate, store: system.events, calendar: system.calendar, now: system.now),
            ContactsTool(gate: gate, store: system.contacts, memory: system.memory),
            FilesTool(gate: gate, paths: paths, process: system.process, workspace: system.workspace, searchInside: system.searchInsideFiles),
            ShellTool(gate: gate, paths: paths, process: system.process),
            WebTool(gate: gate, fetcher: system.fetcher, searcher: system.search, searchPath: system.searchPath),
            ClipboardTool(gate: gate, pasteboard: system.pasteboard),
            NotifyTool(gate: gate, notifier: system.notifier),
            AppsTool(gate: gate, workspace: system.workspace, paths: paths, ownPID: system.ownPID),
            ShortcutsTool(gate: gate, process: system.process, scratch: system.scratch),
            SystemTool(gate: gate, controls: system.controls, process: system.process, scheduler: system.scheduler, calendar: system.calendar, now: system.now),
            MailTool(gate: gate, script: script),
            MessagesTool(gate: gate, script: script)
        ] + (system.browser.map { [BrowseTool(gate: gate, browser: route($0, system), paths: paths, data: system.browserData)] } ?? []) + (watching ? [] : system.memory.map { [MemoryTool(gate: gate, store: $0, userWords: userWords, namespace: memoryNamespace)] } ?? []) + watches
            + (system.personal.map { [PersonalTool(gate: gate, personal: $0, access: { [leaves = system.personalSendsTo != nil] in await system.personalAccess(leaves) }, calendar: system.calendar, now: system.now, sendsTo: system.personalSendsTo)] } ?? [])
            + (system.chats.map { [ChatSearchTool(gate: gate, chats: $0, calendar: system.calendar, now: system.now, current: system.currentChat)] } ?? [])
            + (system.brief.map { [BriefTool(gate: gate, builder: $0, calendar: system.calendar, now: system.now, held: system.heldForBrief, release: system.releaseHeldForBrief, withheld: system.briefWithheld)] } ?? [])
            + (system.webKit.map { [VaultFillTool(gate: gate, browser: $0)] } ?? [])
            + (system.safari.map { safari -> [any Tool] in safari.enabled ? [SafariTool(gate: gate, connector: safari)] : [] } ?? [])
    }

    static func route(_ chromium: ChromiumBrowser, _ system: ToolSystem) -> any BrowserDriving {
        system.extensionBridge == nil && system.webKit == nil ? chromium : BrowserRouter(chromium: chromium, bridge: system.extensionBridge, allowed: system.extensionAllowed, agree: system.agreeToExtension, webKit: system.webKit, engine: system.browserEngine)
    }

    /// `card`, built for one turn. It is kept out of `make` so a small window defers it with the other rarely used tools,
    /// and it is never asked about: a card only shows something, and a press on it comes back as the user's own message, or runs its own tool call through the gate.
    public static func cards(sources: CardSources? = nil, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, taskID: taskID, caller: caller)
        let board = WidgetBoard(trace: trace, sources: sources, taskID: taskID, userWords: userWords)
        return [CardTool(gate: gate, board: board)]
    }

    /// `settings`, `models`, `connections` and `memory_edit`, built for one turn. Like `card` they stay out of `make`, so the base tool set keeps its size and a small window defers them.
    /// Only the person's own request gets them: a watch, a task or a call from outside has nobody to answer the cards, and a changed setting there would outlast the run.
    public static func selfControl(_ system: ToolSystem, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, userWords: String = "", taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        guard TurnSource.allCases.first(where: { $0.caller == caller })?.isPersonsOwnRequest == true else { return [] }
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller)
        let log = system.selfUndo
        let own: [any Tool] = system.selfControl.map { [SettingsTool(gate: gate, control: $0, log: log), ModelsTool(gate: gate, control: $0, log: log), ConnectionsTool(gate: gate, control: $0, log: log)] } ?? []
        return own + (system.memory.map { [MemoryEditTool(gate: gate, store: $0, userWords: userWords)] } ?? [])
    }

    /// `automation`, built for every turn that has tools and always listed (`ToolDeferral.core`), so a script never lands in another tool's fields.
    public static func automation(_ system: ToolSystem, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, undo: system.undo, taskID: taskID, caller: caller)
        return [AutomationTool(gate: gate, process: system.process)]
    }

    public static func nowLine(now: Date, calendar: Calendar) -> String {
        "Now: \(calendar.compact(now)) \(calendar.timeZone.identifier)."
    }
}

extension UndoJournal {
    /// Reverses one change using the real stores in `system`, and marks it done. A second call throws `alreadyUndone`.
    @discardableResult
    public func undo(_ id: String, using system: ToolSystem) async throws -> String {
        try await undo(id, using: UndoTargets(workspace: system.workspace, events: system.events, pasteboard: system.pasteboard, memory: system.memory, cancelScheduled: system.cancelScheduled))
    }
}

extension CardSources {
    public convenience init(_ system: ToolSystem, tasks: (any TaskStoring)? = nil) { self.init(system, tasks: tasks, grant: LiveGrants.status) }

    convenience init(_ system: ToolSystem, tasks: (any TaskStoring)?, grant: @escaping @Sendable (Access) -> Grant) {
        self.init(events: system.events, tasks: tasks, control: system.selfControl, calendar: system.calendar, now: system.now, home: system.home, protectedFolders: system.protectedFolders, grant: grant)
    }
}

extension RickTools {
    /// `update_plan`, built for one turn. Kept out of `make` so the core set can list it. `state` is the turn's plan, which a caller keeps to read the finished plan.
    public static func plan(approver: Approver, trace: ToolTrace, taskID: TaskID? = nil, caller: String = "chat", state: PlanState = PlanState(), checks: PlanChecks = PlanChecks()) -> any Tool {
        state.recheck = { await checks.recheck($0) }
        state.glance = { checks.glance($0) }
        return UpdatePlanTool(gate: ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller), plan: state, checks: checks)
    }
}
