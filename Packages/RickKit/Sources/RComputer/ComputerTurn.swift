import Foundation
import FoundationModels
import RChat
import RHome
import RMCP

/// Everything computer use needs for one chat turn: the driver's tools under this turn's session label, and the per-app permission they share.
@MainActor
public final class ComputerTurn {
    private let backend: DeferredBackend
    private let trace: ToolTrace
    private let consent: AppConsent
    private let budget = ComputerBudget()
    private let journal: AgentTaskJournal?
    private let parentTaskID: TaskID?
    private let skillLibrary: SkillLibrary?
    private let skills: [RickSkill]
    private let readOnly: Bool
    private let status: ComputerUseStatus
    private let session: String
    private let awake = DisplayAwake()
    private let ownership = ComputerOwnership()
    private let gate: DriverTurnGate
    private var worker: DesktopWorkerSession?
    private var ended = false
    private lazy var driverTools: [DriverTool] = driverTools(named: DriverToolNames.all)

    private func driverTools(named names: Set<String>) -> [DriverTool] {
        let hooks = gate.hooks
        do { return try DriverToolCatalog.bundled.tools(named: names, session: session, gate: hooks.gate, after: hooks.after, refine: hooks.refine, trace: trace, describe: hooks.describe, locate: hooks.locate) }
        catch {
            RickLog.fault("The computer driver's tools could not be built: \(error.localizedDescription)")
            return []
        }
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
            var tools: [any Tool] = driverTools(named: DriverToolNames.all).map { WorkerTool(base: $0, budget: meter) }
            if let skillLibrary, !skills.isEmpty {
                // Instruction reads only: workers never connect skill MCP servers or gain
                // shell execution through a workflow. Calls share the worker ceiling.
                tools.append(WorkerTool(base: SkillReadTool(library: skillLibrary, enabled: Set(skills.map(\.name)), trace: trace), budget: meter))
            }
            return FoundationChatModel(backend: await backend(), tools: tools.filter { WorkerRole.mac.allows($0.name) }, trace: trace)
        }
        worker = session
        return session
    }

    public convenience init(backend: LocalBackend, approver: Approver, trace: ToolTrace, instructions: String, maxTokens: Int,
                journal: AgentTaskJournal? = nil, parentTaskID: TaskID? = nil, caller: String = "chat", skillLibrary: SkillLibrary? = nil, skills: [RickSkill] = [], readOnly: Bool = false,
                status: ComputerUseStatus = ComputerUseStatus(), seesImages: @escaping @Sendable () async -> Bool = { true }) {
        self.init(backend: DeferredBackend(backend), approver: approver, trace: trace, instructions: instructions, maxTokens: maxTokens, journal: journal,
                  parentTaskID: parentTaskID, caller: caller, skillLibrary: skillLibrary, skills: skills, readOnly: readOnly, status: status, seesImages: seesImages)
    }

    public init(backend: DeferredBackend, approver: Approver, trace: ToolTrace, instructions: String, maxTokens: Int,
                journal: AgentTaskJournal? = nil, parentTaskID: TaskID? = nil, caller: String = "chat", skillLibrary: SkillLibrary? = nil, skills: [RickSkill] = [], readOnly: Bool = false,
                status: ComputerUseStatus = ComputerUseStatus(), seesImages: @escaping @Sendable () async -> Bool = { true }) {
        self.backend = backend; self.trace = trace; self.status = status
        let consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true, taskID: parentTaskID, caller: caller),
                                 approveSensitive: approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true, taskID: parentTaskID, caller: caller),
                                 controlOn: { approver.appControl }, sensitiveIDs: { approver.sensitiveApps })
        consent.claims = .shared
        self.consent = consent
        gate = DriverTurnGate(consent: consent, budget: budget, audit: { [parentTaskID] action, summary, risk in
            let authorization = try await approver.note(ApprovalRequest(tool: "computer", action: action, summary: summary, risk: risk, taskID: parentTaskID, caller: caller))
            return { result in await approver.finish(authorization, error: nil, undo: nil, result: result) }
        }, status: status, awake: awake, readOnly: readOnly, taskID: parentTaskID, controlOn: { approver.appControl }, seesImages: seesImages)
        session = "rick-" + (parentTaskID ?? UUID().uuidString.prefix(8).lowercased())
        self.journal = journal; self.parentTaskID = parentTaskID
        self.skillLibrary = skillLibrary; self.skills = skills
        self.readOnly = readOnly
        ComputerTrace.startWatching()
    }

    /// The driver's tools and `desktop_worker`. The same list whether or not the turn is read-only, so it does not change with the message; a read-only turn refuses input and the worker when they are called.
    public var tools: [any Tool] {
        let validate: @MainActor @Sendable () throws -> Void = { [weak self] in
            guard let self, !ended else { throw SoftFailure("Computer turn ended.") }
            guard worker?.isRunning != true else {
                throw SoftFailure("The delegated worker owns this turn's computer tools. Wait for its report before using them directly.")
            }
        }
        let byName = Dictionary(uniqueKeysWithValues: driverTools.map { ($0.name, $0) })
        let replay = DriverReplayTool(skills: skills, trace: trace) { name, arguments in
            guard let tool = byName[name] else { throw SoftFailure("The computer driver has no tool \(name).") }
            return try await tool.run(.object(arguments))
        }
        return driverTools.map { TurnComputerTool(base: $0, validate: validate, ownership: ownership, shared: true) }
            + [TurnComputerTool(base: replay, validate: validate, ownership: ownership, shared: true), DesktopWorkerTool(session: workerSession(), readOnly: readOnly)]
    }

    /// One read of a control in `app` for a plan step's check: with `text` empty the control must exist, else it must hold exactly `text`. `met` is nil when the app cannot answer.
    /// It reads the accessibility tree itself and never through the driver, whose reads would replace the tokens the model holds.
    public func readElement(app: String, label: String, text: String) async -> (met: Bool?, evidence: String) {
        guard !ended else { return (nil, "Computer control ended.") }
        guard ComputerPermissions.current.accessibility else { return (nil, ComputerPermissions.accessibilityMessage) }
        if text.isEmpty {
            let found = await ScreenLocator.exists(app: app, role: "", title: label)
            return (found, found ? "\(label) is in \(app)." : "\(app) has no \(label).")
        }
        guard let sighting = await ScreenLocator.locate(app: app, role: "", title: label) else { return (nil, "\(label) is not readable in \(app).") }
        return (sighting.value == text, sighting.value)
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

    /// False until the turn's first driver call, and after the turn ends. Without a call no element token can resolve.
    public var hasDriver: Bool { gate.used && !ended }

    /// The screen frame of a token from this turn's latest `get_window_state` of its window. Nil when that read did not list it: only reads with `tree_format` "elements" or "both" carry frames.
    /// It never reads the window itself, since a read replaces the tokens the model holds.
    public func frame(ofToken token: String) async -> CGRect? { ended ? nil : gate.frames.frame(ofToken: token) }

    /// A rect in a window's screenshot pixels, as `get_window_state` reports them, as screen points. Nil until that window has been read this turn.
    public func screenRect(window: Int, pixels: CGRect) -> CGRect? {
        ended ? nil : gate.frames.screenRect(window: window, pixels: pixels, now: WindowCatalog.window(id: window)?.bounds)
    }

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

    /// Ends the turn: ends the driver's session, releases the apps it claimed, and clears the pill.
    public func finish() {
        defer { awake.off() }
        ownership.finish()
        consent.releaseClaims()
        guard !ended else { return }
        ended = true
        ComputerTrace.stopWatching()
        worker?.finish(); status.end()
        if gate.used { Task { [session] in _ = try? await DriverHost.shared.call(name: "end_session", arguments: .object(["session": .string(session)])) } }
    }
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

extension TurnComputerTool: ScreenCall where Base: ScreenCall {}
