import Foundation
import FoundationModels
import RChat
import RHome
import RMCP

/// Everything computer use needs for one chat turn: the accessibility session and the per-app permission it shares.
@MainActor
public final class ComputerTurn {
    private let backend: DeferredBackend
    private let trace: ToolTrace
    private let instructions: String
    private let maxTokens: Int
    private let status: ComputerUseStatus
    private let consent: AppConsent
    private let realPointer: @Sendable () async -> Bool
    private let budget = ComputerBudget()
    private let access: ComputerUseSession
    private let screen: ScreenContextSession
    private let journal: AgentTaskJournal?
    private let parentTaskID: TaskID?
    private let skillLibrary: SkillLibrary?
    private let skills: [RickSkill]
    private let readOnly: Bool
    private var worker: DesktopWorkerSession?
    private var cua: RickComputerDriver?
    private var overlay: DesktopOverlay?
    private var appControl: AppControl?
    private var windowDOM: WindowDOMSession?
    private var ended = false
    private let awake = DisplayAwake()
    private let audit: AppControl.Audit
    private let ownership = ComputerOwnership()

    private func sharedOverlay() -> DesktopOverlay {
        if let overlay { return overlay }
        let shared = DesktopOverlay.shared(status: status)
        overlay = shared
        return shared
    }

    private func driverClient() throws -> RickComputerDriver {
        guard !ended else { throw CancellationError() }
        if let cua { return cua }
        awake.on()
        let cursor = OverlayComputerCursor(sharedOverlay())
        let client = RickComputerDriver.native(cursor: cursor, realPointer: realPointer)
        cua = client
        return client
    }

    private func control() throws -> AppControl {
        if let appControl { return appControl }
        let created = AppControl(client: try driverClient(), consent: consent, budget: budget, trace: trace, results: ResultBudget(contextTokens: backend.contextSize),
                                 realPointer: realPointer, procedure: { [skills] name in skills.first { $0.name == name }?.directory.flatMap(DemoProcedure.load) },
                                 seesImages: { [backend] in await backend().supportsImages },
                                 imageLimit: { [backend] in let loaded = await backend(); return .of(provider: loaded.provider, model: loaded.modelName) }, overlay: sharedOverlay(), audit: audit)
        appControl = created
        return created
    }

    private var controlProvider: @MainActor @Sendable () throws -> AppControl {
        { [weak self] in
            guard let self else { throw CancellationError() }
            return try self.control()
        }
    }

    /// Shared by the turn's own `window_dom` tools and the worker's, so a tab bound by one is verified by the other. The driver starts on the first call, not when the tools are listed.
    private func domSession() -> WindowDOMSession {
        if let windowDOM { return windowDOM }
        let created = WindowDOMSession(client: DeferredDriver { [weak self] in
            guard let self else { throw CancellationError() }
            return try self.driverClient()
        }, consent: consent, budget: budget, trace: trace)
        windowDOM = created
        return created
    }

    private func workerSession() -> DesktopWorkerSession {
        if let worker { return worker }
        let catalog = skills.prefix(12).map { "\($0.name): \(String($0.description.prefix(140)))" }.joined(separator: "\n")
        let session = DesktopWorkerSession(trace: trace, timeout: WorkerRole.mac.budget.wallClock, journal: journal, workflowInstructions: DesktopWorkflows.workerGuidance + (catalog.isEmpty ? "" : "\nAvailable skills; read with read_skill when relevant:\n" + catalog), stopComputer: { [weak self] in self?.finish() }, completionCheck: { [backend] goal, report, receipts in
            try await TaskCompletionChecker(backend: await backend()).check(goal: goal, report: report, receipts: receipts)
        }, admit: { [ownership] in
            let id = try ownership.acquire(.worker)
            return { ownership.release(id) }
        }, parentTaskID: parentTaskID, role: .mac) { [weak self] meter in
            guard let self else { throw CancellationError() }
            let computer: any Tool = readOnly ? WorkerTool(base: ReadOnlyComputerTool(control: controlProvider), budget: meter) : WorkerTool(base: ComputerTool(control: controlProvider), budget: meter)
            var tools: [any Tool] = [
                computer,
                WorkerTool(base: TaskVerificationTool(session: access), budget: meter)
            ]
            if let skillLibrary, !skills.isEmpty {
                // Instruction reads only: workers never connect skill MCP servers or gain
                // shell execution through a workflow. Calls share the worker ceiling.
                tools.append(WorkerTool(base: SkillReadTool(library: skillLibrary, enabled: Set(skills.map(\.name)), trace: trace), budget: meter))
            }
            let client = try driverClient()
            let session = windowDOM ?? WindowDOMSession(client: client, consent: consent, budget: budget, trace: trace)
            windowDOM = session
            tools.append(WorkerTool(base: WindowDOMTool(session: session), budget: meter))
            tools.append(WorkerTool(base: WindowDOMVerificationTool(session: session), budget: meter))
            return FoundationChatModel(backend: await backend(), tools: tools.filter { WorkerRole.mac.allows($0.name) }, trace: trace)
        }
        worker = session
        return session
    }

    public convenience init(backend: LocalBackend, approver: Approver, trace: ToolTrace, instructions: String, maxTokens: Int,
                journal: AgentTaskJournal? = nil, parentTaskID: TaskID? = nil, caller: String = "chat", skillLibrary: SkillLibrary? = nil, skills: [RickSkill] = [], readOnly: Bool = false,
                status: ComputerUseStatus = ComputerUseStatus()) {
        self.init(backend: DeferredBackend(backend), approver: approver, trace: trace, instructions: instructions, maxTokens: maxTokens, journal: journal,
                  parentTaskID: parentTaskID, caller: caller, skillLibrary: skillLibrary, skills: skills, readOnly: readOnly, status: status)
    }

    public init(backend: DeferredBackend, approver: Approver, trace: ToolTrace, instructions: String, maxTokens: Int,
                journal: AgentTaskJournal? = nil, parentTaskID: TaskID? = nil, caller: String = "chat", skillLibrary: SkillLibrary? = nil, skills: [RickSkill] = [], readOnly: Bool = false,
                status: ComputerUseStatus = ComputerUseStatus()) {
        self.backend = backend; self.trace = trace; self.instructions = instructions; self.maxTokens = maxTokens; self.status = status
        consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true, taskID: parentTaskID, caller: caller),
                             approveSensitive: approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true, taskID: parentTaskID, caller: caller),
                             controlOn: { approver.appControl }, sensitiveIDs: { approver.sensitiveApps })
        consent.claims = .shared
        audit = { [parentTaskID] action, summary, risk in
            let authorization = try await approver.note(ApprovalRequest(tool: "computer", action: action, summary: summary, risk: risk, taskID: parentTaskID, caller: caller))
            return { result in await approver.finish(authorization, error: nil, undo: nil, result: result) }
        }
        realPointer = { await approver.appControl }
        access = ComputerUseSession(trace: trace)
        screen = ScreenContextSession(backend: backend, trace: trace)
        self.journal = journal; self.parentTaskID = parentTaskID
        self.skillLibrary = skillLibrary; self.skills = skills
        self.readOnly = readOnly
        ComputerTrace.startWatching()
    }

    public var tools: [any Tool] {
        let validate: @MainActor @Sendable () throws -> Void = { [weak self] in
            guard let self, !ended else { throw SoftFailure("Computer turn ended.") }
            guard worker?.isRunning != true else {
                throw SoftFailure("The delegated worker owns this turn's computer tools. Wait for its report before using them directly.")
            }
        }
        // The same three tools whether or not the turn is read-only, so the list does not change with the message; a read-only turn refuses input and the worker when they are called.
        let computer: any Tool = readOnly ? TurnComputerTool(base: ReadOnlyComputerTool(control: controlProvider), validate: validate, ownership: ownership, shared: true)
            : TurnComputerTool(base: ComputerTool(control: controlProvider), validate: validate, ownership: ownership, shared: true)
        let dom = domSession()
        return [computer, TurnComputerTool(base: ScreenContextTool(session: screen), validate: validate, ownership: ownership, shared: true),
         TurnComputerTool(base: TaskVerificationTool(session: access), validate: validate, ownership: ownership, shared: true),
         TurnComputerTool(base: WindowDOMTool(session: dom), validate: validate, ownership: ownership, shared: true),
         TurnComputerTool(base: WindowDOMVerificationTool(session: dom), validate: validate, ownership: ownership, shared: true),
         DesktopWorkerTool(session: workerSession(), readOnly: readOnly)]
    }

    /// One read of a control in `app` for a plan step's check: with `text` empty the control must exist, else it must hold exactly `text`. `met` is nil when the app cannot answer.
    public func readElement(app: String, label: String, text: String) async -> (met: Bool?, evidence: String) {
        guard !ended else { return (nil, "Computer control ended.") }
        do {
            let read = try await control().check(app: app, label: label, text: text)
            return (read.verified == "unknown" ? nil : read.verified == "true", read.text)
        } catch is CancellationError { return (nil, "Cancelled.") }
        catch { return (nil, AppControl.render(error)) }
    }

    /// The independent review of a turn that says it is done: the same checker a delegated worker's report goes through, given the plan checks the host just read again as its observations.
    /// Nil when the turn never drove the computer, nothing read as met, or the reviewer could not answer. Unmet and unreadable checks are the caller's to report, so only met ones reach the reviewer.
    public func review(goal: String, report: String, readings: [PlanState.Reading]) async -> (satisfied: Bool, evidence: String)? {
        let met = readings.filter { $0.met == true }
        guard hasDriver, !met.isEmpty else { return nil }
        let receipts = met.map { reading in
            TaskVerificationReceipt(bundleID: reading.check.app, target: reading.check.target, role: reading.check.kind.rawValue, attribute: reading.check.kind == .value ? "value" : "exists", expected: reading.check.expected,
                                    actual: reading.evidence, satisfied: true, observedAt: .now, source: "plan check", context: "Step \(reading.step): \(reading.text)")
        }
        do {
            let verdict = try await TaskCompletionChecker(backend: await backend()).check(goal: goal, report: report, receipts: receipts)
            return (verdict.satisfied, verdict.evidence)
        } catch { return nil }
    }

    /// False until the turn's first computer call creates the driver, and after the turn ends. Without a driver no element token can resolve.
    public var hasDriver: Bool { cua != nil && !ended }

    /// The screen frame of a row token from this turn's latest `get_window_state`. Nil when the token is stale or its row has no position.
    public func frame(ofToken token: String) async -> CGRect? { await cua?.frame(ofToken: token) }

    /// A rect in a window's screenshot pixels, as `get_window_state` reports them, as screen points. Nil without a screenshot of that window.
    public func screenRect(window: Int, pixels: CGRect) -> CGRect? { appControl?.screenRect(window: window, pixels: pixels) }

    public func modelForResumingTask(_ checkpointID: String) -> any ChatModel {
        CheckpointResumeModel(trace: trace) { [self] in
            guard !ended else { throw SoftFailure("Computer turn ended.") }
            return try await workerSession().run("", resuming: checkpointID)
        }
    }

    /// The model of a crew's Mac helper: its turn is one desktop worker run on the helper's own task `id`, with the worker's checks and limits.
    public func modelForCrewWorker(_ id: TaskID, goal: String) -> any ChatModel {
        CheckpointResumeModel(trace: trace) { [self] in
            guard !ended else { throw SoftFailure("Computer turn ended.") }
            return try await workerSession().run(goal, adopting: id)
        }
    }

    /// Ends the turn: removes the cursor and Stop panel and stops watching for input.
    public func finish() {
        defer { awake.off() }
        ownership.finish()
        consent.releaseClaims()
        if !ended { ComputerTrace.stopWatching() }
        ended = true; ComputerTarget.pid = nil; worker?.finish(); access.finish(); screen.finish(); windowDOM?.finish()
        overlay?.hide()
        // The control ends its driver sessions first, then closes the driver.
        if let appControl { appControl.finish() } else if let cua { Task { await cua.close() } }
    }
}

private struct DeferredDriver: DesktopDriverCalling {
    let driver: @MainActor @Sendable () throws -> RickComputerDriver
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue { try await driver().call(name, arguments) }
    func close() async {}
}

/// Only the admitted worker may use the shared desktop while it is active. The parent cannot race
/// a tool batch against its child, and the worker receives raw tools without another delegation tool.
/// A `shared` tool lets calls overlap, each serialized per app by `AppLocks`, and only the worker excludes them.
struct TurnComputerTool<Base: Tool>: Tool, SchemaVariant where Base.Arguments: Sendable, Base.Output: Sendable {
    let base: Base
    let validate: @MainActor @Sendable () throws -> Void
    let ownership: ComputerOwnership
    var shared = false
    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
    var schemaVariant: Int { (base as? SchemaVariant)?.schemaVariant ?? 0 }
    var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }
    @MainActor func call(arguments: Base.Arguments) async throws -> Base.Output {
        try validate()
        if shared {
            let admission = try ownership.enterShared()
            defer { ownership.leaveShared(admission) }
            try Task.checkCancellation()
            return try await base.call(arguments: arguments)
        }
        let admission = try ownership.acquire(.parent)
        defer { ownership.release(admission) }
        try Task.checkCancellation()
        return try await base.call(arguments: arguments)
    }
}

extension TurnComputerTool: RepeatTolerant where Base: RepeatTolerant {
    func toleratesRepeat(_ arguments: Base.Arguments) -> Bool { base.toleratesRepeat(arguments) }
}

extension TurnComputerTool: ReadOnlyCall where Base: ReadOnlyCall {
    func isReadOnly(_ arguments: Base.Arguments) -> Bool { base.isReadOnly(arguments) }
}
