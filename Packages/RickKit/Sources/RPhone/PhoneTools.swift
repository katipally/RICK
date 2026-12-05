import Foundation
import FoundationModels
import RBrowser
import RChat
import RHome
import RStore
import RToolsCore

/// The tools a turn on the phone has, and no others. Anything that needs the Mac itself goes through `mac`, which is always last.
public enum PhoneTools {
    /// What the phone's tools read and write. Each is long-lived; only the turn's own state (`approver` gate, trace, words, task) is made per turn.
    public struct Services: Sendable {
        public var memory: MemoryStore
        public var chats: any ChatSearching
        /// Reminders for `schedule` and the agenda `watch` writes to.
        public var scheduler: PhoneScheduler
        public var events: any EventStoring
        public var fetcher: any Fetching
        public var search: WebSearch
        public var searchPath: @Sendable () async -> SearchPath
        public var undo: UndoJournal
        public var work: any MacWorking
        /// The browser `browse` drives; without one that tool is not offered.
        public var browser: PhoneBrowser?
        /// Bookmarks and history imported from another browser, which `browse` searches and opens by title.
        public var browserData: BrowserDataStore?
        public var calendar: Calendar
        public var now: @Sendable () -> Date
        /// The device's readers and per-source switches. The calendar, reminders, location, contacts and health tools are offered only while their switch is on.
        public var context: PhoneContext
        public init(memory: MemoryStore, chats: any ChatSearching, scheduler: PhoneScheduler, events: any EventStoring, fetcher: any Fetching, search: WebSearch, searchPath: @escaping @Sendable () async -> SearchPath,
                    undo: UndoJournal, work: any MacWorking, browser: PhoneBrowser? = nil, browserData: BrowserDataStore? = nil, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }, context: PhoneContext = PhoneContext()) {
            self.memory = memory; self.chats = chats; self.scheduler = scheduler; self.events = events; self.fetcher = fetcher; self.search = search; self.searchPath = searchPath
            self.undo = undo; self.work = work; self.browser = browser; self.browserData = browserData; self.calendar = calendar; self.now = now; self.context = context
        }
    }

    /// Where `browse` may upload from: nowhere. The app's own folder is protected whole, so no file of Rick's can leave through a page.
    private static var sandboxPaths: FilePaths {
        let home = URL(filePath: NSHomeDirectory())
        return FilePaths(home: home, protected: [home])
    }

    /// `react` places Rick's reaction on the message the turn answers.
    /// `conversation` is the thread the turn belongs to: `chat_search` leaves it out of results and `mac` files its task under it. `question` and `plan` belong to the turn: the first is read after it ends, the second by whoever shows the plan.
    /// `macOnly` gives a model too small for the whole list just `mac`, whose short schema fits, so it can still hand work to the Mac.
    public static func make(_ services: Services, approver: Approver, trace: ToolTrace, results: ResultBudget, userWords: String, taskID: TaskID?, conversation: String, question: QuestionBox, plan: PlanState, react: (@Sendable (String) async throws -> Void)? = nil, macOnly: Bool = false) -> [any Tool] {
        let caller = "chat"
        let gate = ToolGate(approver: approver, trace: trace, results: results, undo: services.undo, taskID: taskID, caller: caller)
        guard !macOnly else { return [MacHandoffTool(gate: gate, work: services.work, conversation: conversation)] }
        let consent = services.context.consent
        var tools: [any Tool] = []
        if consent.isOn(.calendar) { tools.append(CalendarTool(gate: gate, store: services.events, calendar: services.calendar, now: services.now)) }
        if consent.isOn(.reminders) { tools.append(RemindersTool(gate: gate, store: services.events, calendar: services.calendar, now: services.now)) }
        tools += [
            WebTool(gate: gate, fetcher: services.fetcher, searcher: services.search, searchPath: services.searchPath),
            MemoryTool(gate: gate, store: services.memory, userWords: userWords),
            ChatSearchTool(gate: gate, chats: services.chats, calendar: services.calendar, now: services.now, current: conversation),
            ScheduleTool(service: services.scheduler, approver: approver, trace: trace, calendar: services.calendar, now: services.now, userWords: userWords, undo: services.undo, taskID: taskID, caller: caller),
            WatchTool(agenda: services.scheduler.agenda, gate: gate, now: services.scheduler.now, zone: services.scheduler.zone, allowsFiles: false),
            MemoryEditTool(gate: gate, store: services.memory, userWords: userWords),
            CardTool(gate: ToolGate(approver: approver, trace: trace, results: results, taskID: taskID, caller: caller), board: WidgetBoard(trace: trace, taskID: taskID, userWords: userWords)),
            UpdatePlanTool(gate: ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller), plan: plan),
            AskUserTool(box: question, approver: approver, trace: trace, taskID: taskID, caller: caller)
        ]
        if consent.isOn(.location), services.context.location != nil { tools.append(PhoneLocationTool(gate: gate, context: services.context)) }
        if consent.isOn(.contacts), services.context.contacts != nil { tools.append(PhoneContactsTool(gate: gate, context: services.context)) }
        if consent.anyHealth, services.context.health != nil { tools.append(PhoneHealthTool(gate: gate, context: services.context)) }
        if let phoneBrowser = services.browser {
            tools.append(BrowseTool(gate: gate, browser: phoneBrowser.browser, paths: Self.sandboxPaths, data: services.browserData))
            tools.append(VaultFillTool(gate: gate, browser: phoneBrowser.browser))
        }
        if let react { tools.append(ReactTool(approver: approver, trace: trace, taskID: taskID, caller: caller, place: react)) }
        tools.append(MacHandoffTool(gate: gate, work: services.work, conversation: conversation))
        return tools
    }
}
