import Foundation
import FoundationModels

/// Everything computer use needs for one chat turn: the accessibility session and the per-app permission it shares.
@MainActor
public final class ComputerTurn {
    private let backend: DeferredBackend
    private let trace: ToolTrace
    private let instructions: String
    private let maxTokens: Int
    private let stop: @MainActor @Sendable () -> Void
    private let consent: AppConsent
    private let budget = ComputerBudget()
    private let access: ComputerUseSession
    private let screen: ScreenContextSession
    private let journal: AgentTaskJournal?
    private let parentTaskID: TaskID?
    private let skillLibrary: SkillLibrary?
    private let skills: [RickSkill]
    private let readOnly: Bool
    private var worker: DesktopWorkerSession?
    private var cua: EmbeddedCUADriver?
    private var appControl: AppControl?
    private var windowDOM: WindowDOMSession?
    private var emergencyStop: ComputerEmergencyStop?
    private var ended = false
    private let ownership = ComputerOwnership()

    private func driverClient() throws -> EmbeddedCUADriver {
        guard !ended else { throw CancellationError() }
        if let cua { return cua }
        guard let package = CUADriverPackage.bundled() else {
            throw SoftFailure("The reviewed background driver is not bundled. Run prepare-cua-driver.sh and rebuild Rick; no foreground fallback was started.")
        }
        let client = EmbeddedCUADriver(package: package)
        cua = client
        emergencyStop = ComputerEmergencyStop(stop: stop)
        return client
    }

    private func control() throws -> AppControl {
        if let appControl { return appControl }
        let created = AppControl(client: try driverClient(), consent: consent, budget: budget, trace: trace, results: ResultBudget(contextTokens: backend.contextSize),
                                 overlay: DesktopOverlay(stop: stop))
        appControl = created
        return created
    }

    private var controlProvider: @MainActor @Sendable () throws -> AppControl {
        { [weak self] in
            guard let self else { throw CancellationError() }
            return try self.control()
        }
    }

    private func workerSession() -> DesktopWorkerSession {
        if let worker { return worker }
        let catalog = skills.prefix(12).map { "\($0.name): \(String($0.description.prefix(140)))" }.joined(separator: "\n")
        let session = DesktopWorkerSession(trace: trace, journal: journal, workflowInstructions: DesktopWorkflows.guidance + (catalog.isEmpty ? "" : "\nAvailable skills; read with read_skill when relevant:\n" + catalog), stopComputer: { [weak self] in self?.finish() }, completionCheck: { [backend] goal, report, receipts in
            try await TaskCompletionChecker(backend: await backend()).check(goal: goal, report: report, receipts: receipts)
        }, admit: { [ownership] in
            let id = try ownership.acquire(.worker)
            return { ownership.release(id) }
        }, parentTaskID: parentTaskID) { [weak self] meter in
            guard let self else { throw CancellationError() }
            let computer: any Tool = readOnly ? WorkerTool(base: ReadOnlyComputerTool(control: controlProvider), budget: meter) : WorkerTool(base: ComputerTool(control: controlProvider), budget: meter)
            var tools: [any Tool] = [
                computer,
                WorkerTool(base: ScreenContextTool(session: screen), budget: meter),
                WorkerTool(base: TaskVerificationTool(session: access), budget: meter)
            ]
            if let skillLibrary, !skills.isEmpty {
                // Instruction reads only: workers never connect skill MCP servers or gain
                // shell execution through a workflow. Calls share the worker ceiling.
                tools.append(WorkerTool(base: SkillReadTool(library: skillLibrary, enabled: Set(skills.map(\.name)), trace: trace), budget: meter))
            }
            if CUADriverPackage.bundled() != nil {
                let client = try driverClient()
                let session = windowDOM ?? WindowDOMSession(client: client, consent: consent, budget: budget, trace: trace)
                windowDOM = session
                tools.append(WorkerTool(base: WindowDOMTool(session: session), budget: meter))
                tools.append(WorkerTool(base: WindowDOMVerificationTool(session: session), budget: meter))
            }
            return FoundationChatModel(backend: await backend(), tools: tools, trace: trace)
        }
        worker = session
        return session
    }

    public convenience init(backend: LocalBackend, approver: Approver, trace: ToolTrace, instructions: String, maxTokens: Int,
                journal: AgentTaskJournal? = nil, parentTaskID: TaskID? = nil, caller: String = "chat", skillLibrary: SkillLibrary? = nil, skills: [RickSkill] = [], readOnly: Bool = false,
                intent: TurnIntent = .desktop, stop: @escaping @MainActor @Sendable () -> Void) {
        self.init(backend: DeferredBackend(backend), approver: approver, trace: trace, instructions: instructions, maxTokens: maxTokens, journal: journal,
                  parentTaskID: parentTaskID, caller: caller, skillLibrary: skillLibrary, skills: skills, readOnly: readOnly, intent: intent, stop: stop)
    }

    public init(backend: DeferredBackend, approver: Approver, trace: ToolTrace, instructions: String, maxTokens: Int,
                journal: AgentTaskJournal? = nil, parentTaskID: TaskID? = nil, caller: String = "chat", skillLibrary: SkillLibrary? = nil, skills: [RickSkill] = [], readOnly: Bool = false,
                intent: TurnIntent = .desktop, stop: @escaping @MainActor @Sendable () -> Void) {
        self.backend = backend; self.trace = trace; self.instructions = instructions; self.maxTokens = maxTokens; self.stop = stop
        consent = AppConsent(approveApp: approver.approval(tool: "computer", action: "app", risk: .system, taskID: parentTaskID, caller: caller),
                             approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, taskID: parentTaskID, caller: caller))
        consent.claims = .shared
        access = ComputerUseSession(budget: budget, trace: trace)
        screen = ScreenContextSession(backend: backend, trace: trace, intent: intent)
        self.journal = journal; self.parentTaskID = parentTaskID
        self.skillLibrary = skillLibrary; self.skills = skills
        self.readOnly = readOnly
    }

    public var tools: [any Tool] {
        let validate: @MainActor @Sendable () throws -> Void = { [weak self] in
            guard let self, !ended else { throw SoftFailure("Computer turn ended.") }
            guard worker?.isRunning != true else {
                throw SoftFailure("The delegated worker owns this turn's computer tools. Wait for its report before using them directly.")
            }
        }
        if readOnly {
            return [TurnComputerTool(base: ReadOnlyComputerTool(control: controlProvider), validate: validate, ownership: ownership, shared: true),
                    TurnComputerTool(base: ScreenContextTool(session: screen), validate: validate, ownership: ownership, shared: true)]
        }
        return [TurnComputerTool(base: ComputerTool(control: controlProvider), validate: validate, ownership: ownership, shared: true),
         TurnComputerTool(base: ScreenContextTool(session: screen), validate: validate, ownership: ownership, shared: true),
         DesktopWorkerTool(session: workerSession())]
    }

    public func modelForResumingTask(_ checkpointID: String) -> any ChatModel {
        CheckpointResumeModel(trace: trace) { [self] in
            guard !ended else { throw SoftFailure("Computer turn ended.") }
            return try await workerSession().run("", resuming: checkpointID)
        }
    }

    /// Ends the turn: removes the cursor and Stop panel and stops watching for input.
    public func finish() {
        ownership.finish()
        consent.releaseClaims()
        ended = true; worker?.finish(); access.finish(); screen.finish(); windowDOM?.finish()
        emergencyStop?.finish(); emergencyStop = nil
        // The control ends its driver sessions first, then closes the driver.
        if let appControl { appControl.finish() } else if let cua { Task { await cua.close() } }
    }
}

/// Only the admitted worker may use the shared desktop while it is active. The parent cannot race
/// a tool batch against its child, and the worker receives raw tools without another delegation tool.
/// A `shared` tool lets calls overlap, each serialized per app by `AppLocks`, and only the worker excludes them.
struct TurnComputerTool<Base: Tool>: Tool where Base.Arguments: Sendable, Base.Output: Sendable {
    let base: Base
    let validate: @MainActor @Sendable () throws -> Void
    let ownership: ComputerOwnership
    var shared = false
    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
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
