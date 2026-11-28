import Foundation
import FoundationModels
import RChat
import RHome
import RToolsCore

/// The tools a turn on the phone has, and no others. Anything that needs the Mac itself goes through `mac`, which is always last.
public enum PhoneTools {
    /// What the phone's tools read and write. Each is long-lived; only the turn's own state (`approver` gate, trace, words, task) is made per turn.
    public struct Services: Sendable {
        public var memory: MemoryStore
        public var chats: any ChatSearching
        public var scheduler: any Scheduling
        public var events: any EventStoring
        public var fetcher: any Fetching
        public var search: WebSearch
        public var searchPath: @Sendable () async -> SearchPath
        public var undo: UndoJournal
        public var work: any MacWorking
        public var calendar: Calendar
        public var now: @Sendable () -> Date
        public init(memory: MemoryStore, chats: any ChatSearching, scheduler: any Scheduling, events: any EventStoring, fetcher: any Fetching, search: WebSearch, searchPath: @escaping @Sendable () async -> SearchPath,
                    undo: UndoJournal, work: any MacWorking, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }) {
            self.memory = memory; self.chats = chats; self.scheduler = scheduler; self.events = events; self.fetcher = fetcher; self.search = search; self.searchPath = searchPath
            self.undo = undo; self.work = work; self.calendar = calendar; self.now = now
        }
    }

    /// `react` places Rick's reaction on the message the turn answers.
    /// `conversation` is the thread the turn belongs to: `chat_search` leaves it out of results and `mac` files its task under it. `question` and `plan` belong to the turn: the first is read after it ends, the second by whoever shows the plan.
    public static func make(_ services: Services, approver: Approver, trace: ToolTrace, results: ResultBudget, userWords: String, taskID: TaskID?, conversation: String, question: QuestionBox, plan: PlanState, react: (@Sendable (String) async throws -> Void)? = nil) -> [any Tool] {
        let caller = "chat"
        let gate = ToolGate(approver: approver, trace: trace, results: results, undo: services.undo, taskID: taskID, caller: caller)
        var tools: [any Tool] = [
            CalendarTool(gate: gate, store: services.events, calendar: services.calendar, now: services.now),
            RemindersTool(gate: gate, store: services.events, calendar: services.calendar, now: services.now),
            WebTool(gate: gate, fetcher: services.fetcher, searcher: services.search, searchPath: services.searchPath),
            MemoryTool(gate: gate, store: services.memory, userWords: userWords),
            ChatSearchTool(gate: gate, chats: services.chats, calendar: services.calendar, now: services.now, current: conversation),
            ScheduleTool(service: services.scheduler, approver: approver, trace: trace, calendar: services.calendar, now: services.now, userWords: userWords, undo: services.undo, taskID: taskID, caller: caller),
            MemoryEditTool(gate: gate, store: services.memory, userWords: userWords),
            CardTool(gate: ToolGate(approver: approver, trace: trace, results: results, taskID: taskID, caller: caller), board: WidgetBoard(trace: trace, taskID: taskID, userWords: userWords)),
            UpdatePlanTool(gate: ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller), plan: plan),
            AskUserTool(box: question, approver: approver, trace: trace, taskID: taskID, caller: caller)
        ]
        if let react { tools.append(ReactTool(approver: approver, trace: trace, taskID: taskID, caller: caller, place: react)) }
        tools.append(MacHandoffTool(gate: gate, work: services.work, conversation: conversation))
        return tools
    }
}
