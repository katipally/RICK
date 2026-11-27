import Foundation
import FoundationModels
import os
@testable import RChat
import RHome
@testable import RTools
import RTestSupport

@MainActor final class ScriptedPresenter: ApprovalPresenter {
    var decisions: [ApprovalDecision]
    private(set) var asked: [ApprovalRequest] = []
    init(_ decisions: [ApprovalDecision] = []) { self.decisions = decisions }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        asked.append(request)
        return decisions.isEmpty ? .allowOnce : decisions.removeFirst()
    }
}

final class TraceLog: Sendable {
    private let events = OSAllocatedUnfairLock(initialState: [ToolStepEvent]())
    func append(_ event: ToolStepEvent) { events.withLock { $0.append(event) } }
    var all: [ToolStepEvent] { events.withLock { $0 } }
    var statuses: [ToolStep.Status] { all.compactMap { if case .finished(_, let status, _, _) = $0 { status } else { nil } } }
    var results: [String] { all.compactMap { if case .finished(_, _, let result, _) = $0 { result } else { nil } } }
}

/// Fixed clock and calendar: Wednesday 2026-10-28 14:30 in Los Angeles.
func testCalendar(_ zone: String = "America/Los_Angeles") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    calendar.locale = Locale(identifier: "en_US")
    calendar.firstWeekday = 1
    return calendar
}
func testNow(_ calendar: Calendar = testCalendar()) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 14, minute: 30))!
}

@MainActor struct Harness {
    let root: URL
    let presenter: ScriptedPresenter
    let settings: ConfigFile<RickSettings>
    let approver: Approver
    let trace = ToolTrace()
    let log = TraceLog()
    var system = ToolSystem()
    let events = FakeEvents()
    let contacts = FakeContacts()
    let process = FakeProcess()
    let fetcher = FakeFetcher()
    let clock = TestClock()
    let pasteboard = FakePasteboard()
    let workspace = FakeWorkspace()
    let notifier = FakeNotifier()
    /// Nil unless asked for: without a journal no write counts as reversible, so every write asks.
    let undo: UndoJournal?

    init(_ decisions: [ApprovalDecision] = [], journal: Bool = false) {
        root = TestScratch.url("rick-tools-\(UUID().uuidString)").resolvingSymlinksInPath()
        try? FileManager.default.createDirectory(at: root.appending(path: "home"), withIntermediateDirectories: true)
        presenter = ScriptedPresenter(decisions)
        settings = ConfigFile(url: TestScratch.url("settings-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try? settings.update { $0.approvalMode = .askOnce }
        approver = Approver(settings: settings, presenter: presenter, sessionPass: .declined)
        let log = log
        trace.attach { log.append($0) }
        system.search = WebSearch(now: { [clock] in clock.now() })
        system.process = process; system.fetcher = fetcher; system.pasteboard = pasteboard; system.workspace = workspace
        system.notifier = notifier; system.events = events; system.contacts = contacts
        system.calendar = testCalendar(); system.now = { testNow() }
        system.home = root.appending(path: "home")
        system.protectedFolders = [root.appending(path: "home/.rick")]
        system.scratch = root
        system.ownPID = 1
        undo = journal ? UndoJournal(directory: root.appending(path: "undo")) : nil
        system.undo = undo
    }

    var home: URL { system.home }
    /// A 16K context, so a full page is still 6000 characters.
    var gate: ToolGate { ToolGate(approver: approver, trace: trace, results: ResultBudget(contextTokens: 16_384), undo: undo) }
    var paths: FilePaths { FilePaths(home: system.home, protected: system.protectedFolders) }
    var tools: [any Tool] { RickTools.make(system, approver: approver, trace: trace, results: ResultBudget(contextTokens: 16_384)) }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    var calendarTool: CalendarTool { CalendarTool(gate: gate, store: events, calendar: system.calendar, now: system.now) }
    var remindersTool: RemindersTool { RemindersTool(gate: gate, store: events, calendar: system.calendar, now: system.now) }
    var filesTool: FilesTool { FilesTool(gate: gate, paths: paths, process: process, workspace: workspace, spotlight: { _, _, _, _ in [] }, extract: { try await ContentExtractor.extract($0, inProcess: true) }) }
    var shellTool: ShellTool { ShellTool(gate: gate, paths: paths, process: process) }
    var webTool: WebTool { WebTool(gate: gate, fetcher: fetcher, searcher: system.search, searchPath: system.searchPath) }
}

actor FakeEvents: EventStoring {
    var items: [EventItem] = []
    var todos: [ReminderItem] = []
    private(set) var calls: [String] = []
    private var counter = 0

    func seed(events: [EventItem] = [], reminders: [ReminderItem] = []) { items = events; todos = reminders }

    /// What a store's cap would leave out of every range.
    var capped = 0
    func capLeaving(_ more: Int) { capped = more }
    func eventPage(from: Date, to: Date) async throws -> RTools.EventPage { RTools.EventPage(items: try await events(from: from, to: to), more: capped) }

    func events(from: Date, to: Date) async throws -> [EventItem] {
        calls.append("events"); return items.filter { $0.start < to && $0.end > from }.sorted { $0.start < $1.start }
    }
    func event(id: String) async throws -> EventItem {
        guard let item = items.first(where: { $0.id == id }) else { throw ChatError.invalidRequest("No event with that id. List events again.") }
        return item
    }
    func addEvent(_ c: EventChange) async throws -> EventItem {
        counter += 1; calls.append("addEvent")
        let item = EventItem(id: "e\(counter)", title: c.title ?? "", start: c.start!, end: c.end ?? c.start!, allDay: c.allDay ?? false, location: c.location ?? "", notes: c.notes ?? "", calendar: c.calendar ?? "Home")
        items.append(item); return item
    }
    func editEvent(id: String, _ c: EventChange) async throws -> EventItem {
        calls.append("editEvent")
        let index = items.firstIndex { $0.id == id }!
        if let v = c.title { items[index].title = v }
        if let v = c.start { items[index].start = v }
        if let v = c.end { items[index].end = v }
        if let v = c.location { items[index].location = v }
        return items[index]
    }
    func removeEvent(id: String) async throws { calls.append("removeEvent"); items.removeAll { $0.id == id } }

    func reminders(includeDone: Bool) async throws -> [ReminderItem] { calls.append("reminders"); return todos.filter { includeDone || !$0.done } }
    func reminder(id: String) async throws -> ReminderItem {
        guard let item = todos.first(where: { $0.id == id }) else { throw ChatError.invalidRequest("No reminder with that id. List reminders again.") }
        return item
    }
    func addReminder(_ c: ReminderChange) async throws -> ReminderItem {
        counter += 1; calls.append("addReminder")
        let item = ReminderItem(id: "r\(counter)", title: c.title ?? "", due: c.due, dueHasTime: c.dueHasTime ?? false, notes: c.notes ?? "", list: c.list ?? "Reminders", repeats: c.repeats)
        todos.append(item); return item
    }
    func editReminder(id: String, _ c: ReminderChange) async throws -> ReminderItem {
        calls.append("editReminder")
        let index = todos.firstIndex { $0.id == id }!
        if let v = c.title { todos[index].title = v }
        if let v = c.done { todos[index].done = v }
        if let v = c.due { todos[index].due = v; todos[index].dueHasTime = c.dueHasTime ?? false }
        if let v = c.repeats { todos[index].repeats = v }
        return todos[index]
    }
    func removeReminder(id: String) async throws { calls.append("removeReminder"); todos.removeAll { $0.id == id } }
}

actor FakeContacts: ContactSearching {
    var people: [ContactItem] = []
    var own: ContactItem?
    func seed(_ people: [ContactItem]) { self.people = people }
    var accounts: [OwnAddress] = []
    func seed(me: ContactItem?) { own = me }
    func seed(accounts: [OwnAddress]) { self.accounts = accounts }
    func me() async throws -> ContactItem? { own }
    func accountAddresses() async -> [OwnAddress] { accounts }
    func search(_ query: String, limit: Int) async throws -> [ContactItem] {
        people.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(limit).map { $0 }
    }
}

final class FakeProcess: ProcessRunning {
    private struct State: Sendable {
        var specs: [ProcessSpec] = []
        var handler: @Sendable (ProcessSpec) -> ProcessResult = { _ in ProcessResult() }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var specs: [ProcessSpec] { state.withLock { $0.specs } }
    func reply(_ handler: @escaping @Sendable (ProcessSpec) -> ProcessResult) { state.withLock { $0.handler = handler } }
    func run(_ spec: ProcessSpec) async throws -> ProcessResult {
        let handler = state.withLock { $0.specs.append(spec); return $0.handler }
        return handler(spec)
    }
}

final class FakeFetcher: Fetching {
    private let state = OSAllocatedUnfairLock(initialState: (requests: [URLRequest](), pages: [String: FetchedPage](), fallback: FetchedPage?.none, failures: [String: [any Error]]()))
    var requests: [URLRequest] { state.withLock { $0.requests } }
    var urls: [URL] { requests.compactMap(\.url) }
    func serve(_ html: String, contentType: String = "text/html; charset=utf-8", status: Int = 200, truncated: Bool = false, retryAfter: Duration? = nil, for host: String? = nil) {
        let page = FetchedPage(status: status, contentType: contentType, data: Data(html.utf8), truncated: truncated, retryAfter: retryAfter)
        state.withLock { if let host { $0.pages[host] = page } else { $0.fallback = page } }
    }
    /// The next `times` requests to `host` throw `error`, then it answers normally.
    func fail(_ error: any Error, times: Int = 1, for host: String) { state.withLock { $0.failures[host, default: []] += Array(repeating: error, count: times) } }
    /// Every request redirects to `host` first, judged as `LiveFetcher` judges a redirect to a new site.
    var redirect: String? { get { moved.withLock { $0 } } set { moved.withLock { $0 = newValue } } }
    private let moved = OSAllocatedUnfairLock<String?>(initialState: nil)
    func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage {
        if let redirect, let reason = await LiveFetcher.judgeRedirect?(redirect) { throw ChatError.invalidRequest("The site redirected. " + reason) }
        let host = request.url?.host() ?? ""
        let outcome = state.withLock { state -> (page: FetchedPage?, error: (any Error)?) in
            state.requests.append(request)
            if !(state.failures[host] ?? []).isEmpty { return (nil, state.failures[host]!.removeFirst()) }
            return (state.pages[host] ?? state.fallback, nil)
        }
        if let error = outcome.error { throw error }
        guard let page = outcome.page else { throw ChatError.unavailable("No internet connection.") }
        return page
    }
}

/// Time for the search chain: only `advance` moves the clock.
final class TestClock: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: testNow())
    func now() -> Date { state.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { state.withLock { $0.addTimeInterval(seconds) } }
}

final class FakePasteboard: Pasteboarding {
    private let text = OSAllocatedUnfairLock<String?>(initialState: nil)
    func read() -> String? { text.withLock { $0 } }
    func write(_ value: String) { text.withLock { $0 = value } }
}

final class FakeWorkspace: Workspacing {
    private let state = OSAllocatedUnfairLock(initialState: (apps: [AppInfo](), launched: [String](), terminated: [Int32](), opened: [URL](), trashed: [URL](), revealed: [URL]()))
    var apps: [AppInfo] { get { state.withLock { $0.apps } } set { state.withLock { $0.apps = newValue } } }
    var launched: [String] { state.withLock { $0.launched } }
    var terminated: [Int32] { state.withLock { $0.terminated } }
    var opened: [URL] { state.withLock { $0.opened } }
    var trashed: [URL] { state.withLock { $0.trashed } }
    var revealed: [URL] { state.withLock { $0.revealed } }
    func runningApps() -> [AppInfo] { apps }
    func launch(_ target: String) async throws -> String { state.withLock { $0.launched.append(target) }; return target }
    func bundleID(of target: String) -> String? { apps.first { $0.name.caseInsensitiveCompare(target) == .orderedSame || $0.bundleID.caseInsensitiveCompare(target) == .orderedSame }?.bundleID }
    func terminate(pid: Int32) -> Bool { state.withLock { $0.terminated.append(pid) }; return true }
    func open(_ url: URL) async throws { state.withLock { $0.opened.append(url) } }
    func trash(_ urls: [URL]) async throws -> [URL: URL] { state.withLock { $0.trashed += urls }; return Dictionary(uniqueKeysWithValues: urls.map { ($0, $0) }) }
    func reveal(_ url: URL) { state.withLock { $0.revealed.append(url) } }
}

final class FakeNotifier: Notifying {
    private let posted = OSAllocatedUnfairLock(initialState: [String]())
    var titles: [String] { posted.withLock { $0 } }
    func post(title: String, body: String) async throws { posted.withLock { $0.append(title) } }
}
