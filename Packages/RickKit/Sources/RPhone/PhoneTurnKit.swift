import Foundation
import GRDB
import RChat
import RCore
import RHome
import RModels
import RStore
import RSync
import RToolsCore
import RTurn
import os

/// The phone's `prepare`: the model, the request and the tools of one turn, built the way the Mac builds them and without what the phone does not have. The system prompt is the Mac's, byte for byte;
/// every difference rides the turn's context.
public final class PhoneTurnKit: Sendable {
    /// Fixed for a given install (the browser is built once), so it caches with the message it rides on.
    public static func phoneNote(hasBrowser: Bool) -> String {
        let browser = hasBrowser ? " You do have a browser, the browse tool, which runs on this phone and stops when the app goes to the background." : ""
        return "This message came from the Rick app on the user's iPhone. Reads are on a small screen: short plain answers, no wide tables. You run on the phone, so the Mac tools named in your instructions (list_apps, get_window_state, run_steps, launch_app, app, shell, files, mail, messages, searching for more tools) are not yours here; the mac tool is how you act on the Mac.\(browser) Anything about the Mac's apps, windows, files, desktop browser sessions or commands, such as closing an app or listing what is open, goes to the mac tool with a complete brief, called in the same reply. Never say you cannot, or tell the user to ask on the Mac, while the mac tool is there to call. Say plainly when you handed work to it."
    }
    /// Phone turns are watched; long work is what the `mac` tool is for.
    static let wallClock = Duration.seconds(10 * 60)
    /// The voice budget the Mac uses: embeddings never delay the first token.
    static let recallBudget = Duration.milliseconds(120)
    static let recentMemory: TimeInterval = 4 * 3_600
    static let finishedWorkShown = 5, reportExcerpt = 300, toldCap = 512
    /// A reply from the on-device model; a cloud model gets `ModelRouter.cloudReplyTokens`.
    static let localReplyTokens = 512

    public let tasks: TaskStore
    private let database: RickDatabase
    private let sessions: SessionManager
    private let home: RickHome
    private let settings: ConfigFile<RickSettings>
    private let approver: Approver
    private let services: PhoneTools.Services
    private let usage: TokenLedger
    private let consent = ConsentLedger()
    private let session: URLSession
    /// Mac tasks the model has been told ended. Memory only, so a relaunch repeats a line once; it is cleared when it outgrows `toldCap`.
    private let told = OSAllocatedUnfairLock(initialState: Set<String>())

    public init(database: RickDatabase, home: RickHome, settings: ConfigFile<RickSettings>, tasks: TaskStore, approver: Approver, services: PhoneTools.Services, usage: TokenLedger, session: URLSession = PhoneFetcher.session) {
        self.database = database; self.sessions = SessionManager(database: database); self.home = home; self.settings = settings; self.tasks = tasks; self.approver = approver; self.services = services; self.usage = usage; self.session = session
    }

    public func prepare(_ job: TurnJob) async throws -> PreparedTurn {
        let span = Perf.begin(.turnPrep)
        defer { Perf.end(span, "source=\(job.source)") }
        guard let conversation = job.conversation else { throw ChatError.invalidRequest("A phone turn belongs to a thread.") }
        let limits = await settings.value
        consent.replace(with: limits.cloudConsent)
        let router = selectedRouter(limits)
        if let blocker = router.blocker() { throw ChatError.unavailable(blocker.noted().message) }
        let apple = router.selection == .apple ? LocalBackend.apple : nil
        let local = DeferredBackend(contextSize: apple?.contextSize ?? 0) { apple ?? LocalBackend.apple }
        let capabilities = await router.capabilities(local: local.contextSize, localSeesImages: false)
        let window = capabilities?.window ?? local.contextSize
        let chatOnly = capabilities?.canUseTools == false

        async let standing = memoryNote(contextTokens: window)
        async let finished = finishedWork(in: conversation)
        let notes = await standing
        let earlier = job.foldSummary == nil ? job.history.compactMap(\.context) : []
        let recall = await recalled(for: job, shown: ([notes] + earlier).joined(separator: "\n"), contextTokens: window)
        let (work, workIDs) = await finished
        let context = [Self.nowLine(services.calendar, services.now()), Self.phoneNote(hasBrowser: services.browser != nil), job.thread?.note ?? "", job.pinnedNotes ?? "", work, recall].filter { !$0.isEmpty }.joined(separator: "\n")
        told.withLock { if $0.count + workIDs.count > Self.toldCap { $0.removeAll() }; $0.formUnion(workIDs) }

        var system = SystemPrompt.text(customInstructions: limits.customInstructions, chatOnly: chatOnly)
        if let note = job.chatNote { system += "\n" + note }
        var request = ModelRequest(system: system + notes, messages: job.history + [NeutralMessage(role: .user, content: job.content)], maxTokens: Self.localReplyTokens, turnContext: context)
        var budget = job.budget ?? TurnBudget.standard
        if job.budget == nil { budget.wallClock = Self.wallClock }
        request.budget = budget
        request.haltsOnLoop = false
        request.allowance = TokenAllowance(turn: max(0, limits.turnUsageLimit - job.spentBefore), day: limits.dailyUsageLimit, ledger: usage)

        let (trace, question) = (ToolTrace(), QuestionBox())
        let results = ResultBudget(contextTokens: window, spill: ResultSpill(folder: home.results))
        let tools = chatOnly ? [] : PhoneTools.make(services, approver: approver, trace: trace, results: results, userWords: job.userWords, taskID: job.taskID, conversation: conversation, question: question, plan: PlanState(), react: reaction(to: job.messageID))
        let steer = job.steer
        let model = await RoutedChatModel.make(router: router, local: local, notices: capabilities?.chatOnlyNotice.map { [$0] } ?? []) {
            FoundationChatModel(backend: $0, tools: RecoveringTools.wrap(tools), trace: trace, steer: steer)
        }
        if router.selection?.leavesMac == true { request.maxTokens = ModelRouter.cloudReplyTokens }
        return PreparedTurn(model: model, request: request, context: context, question: question)
    }

    /// Offered on every turn so the tool list never changes; a turn that answers no message of the person's, such as a continuation, refuses it.
    private func reaction(to messageID: String?) -> @Sendable (String) async throws -> Void {
        { [sessions] emoji in
            guard let messageID else { throw ChatError.invalidRequest("This turn answers no message to react to.") }
            try await sessions.setReaction(emoji, by: .rick, on: messageID)
        }
    }

    private func selectedRouter(_ limits: RickSettings) -> ModelRouter {
        var router = ModelRouter(selection: limits.model.flatMap(SelectedModel.init(setting:)), consent: consent, baseURLs: limits.cloudBaseURLs, session: session)
        router.efforts = limits.reasoningEffort
        router.listsEveryTool = true
        return router
    }

    /// Characters one attached file may take: the Mac's share of the selected model's window, or of the default window when none is selected.
    func attachmentCharacters() async -> Int {
        let router = selectedRouter(await settings.value)
        let local = router.selection == .apple ? LocalBackend.apple.contextSize : 0
        return RickLimits.Context.mentions(window: await router.capabilities(local: local, localSeesImages: false)?.window ?? RickLimits.Context.defaultWindow)
    }

    /// Whether CloudKit has ever acknowledged this thread. A thread it has not seen may run without a lease while iCloud is unreachable, since no other device can hold it. O(log N), one indexed read.
    func hasSynced(segment: String) async -> Bool {
        let name = SyncName.segment(segment)
        return (try? await database.reader.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_record WHERE record_type = 'Segment' AND record_name = ? AND system_fields IS NOT NULL)", arguments: [name])
        }) ?? false
    }

    private static func nowLine(_ calendar: Calendar, _ now: Date) -> String { "Now: \(calendar.compact(now)) \(calendar.timeZone.identifier)." }

    /// The profile and preferences, newline first and sized to the window. They sit in the system text like the Mac's, so the cached prefix is the same.
    private func memoryNote(contextTokens: Int) async -> String {
        let block = await services.memory.standingNote(characters: MemoryStore.standingCharacters(contextTokens: contextTokens))
        return block.isEmpty ? "" : "\n" + block
    }

    /// The facts that fit this message and the ones saved recently, none that `shown` already lists. Keyword and cached-vector ranking past `recallBudget`.
    private func recalled(for job: TurnJob, shown: String, contextTokens: Int) async -> String {
        let query = job.intentWords ?? job.userWords
        guard !query.isEmpty else { return "" }
        let candidates = await services.memory.recallCandidates(matching: query, since: .now.addingTimeInterval(-Self.recentMemory), budget: Self.recallBudget)
        let facts = MemoryStore.recalled(from: candidates, shown: shown, characters: MemoryStore.recallCharacters(contextTokens: contextTokens))
        guard !facts.isEmpty else { return "" }
        if let task = job.taskID { await services.memory.noteRecalled(facts.map(\.id), task: task) }
        return "Memory relevant to this message:\n" + facts.map { "- " + $0.recallLine }.joined(separator: "\n")
    }

    private struct Finished: Sendable { var id: String, title: String, state: String, report: String }

    /// One line per Mac task of this thread that ended since the model was last told, newest first, and their ids. O(log N + rows read) on the conversation index, at most `finishedWorkShown` rows.
    private func finishedWork(in conversation: String) async -> (lines: String, ids: [String]) {
        let rows = (try? await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT id, COALESCE(title, goal) AS title, state, COALESCE(report, '') AS report FROM mac_task WHERE conversation = ? AND state IN ('done', 'failed', 'cancelled') ORDER BY updated_at DESC LIMIT ?",
                             arguments: [conversation, Self.finishedWorkShown * 2]).map { Finished(id: $0["id"], title: $0["title"], state: $0["state"], report: $0["report"]) }
        }) ?? []
        let fresh = told.withLock { seen in rows.filter { !seen.contains($0.id) }.prefix(Self.finishedWorkShown) }
        let lines = fresh.map { "Mac work finished: \($0.title.prefix(120)) (\($0.state)). \($0.report.prefix(Self.reportExcerpt))" }
        return (lines.joined(separator: "\n"), fresh.map(\.id))
    }
}
