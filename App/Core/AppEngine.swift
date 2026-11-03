import AppKit
import FoundationModels
import RChat
import RHome
import REngine
import RStore
import RTools

/// The engine inside Rick.app. The Notch and the `rick` command are both clients of the same tasks, approvals and events.
@MainActor
final class AppEngine {
    static let clientIdentifiers = ["com.rick.app", "com.rick.cli", "rick"]
    private let engine: Engine
    private let core: RickCore
    private let server: EngineServer
    private let awake = StayAwake()
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    init(core: RickCore) throws {
        self.core = core
        let tools: @Sendable (TaskID?) async -> [any Tool] = { taskID in
            // A task started by `rick mcp serve` has the origin `mcp:NAME`; its audit rows say who asked.
            let store = await MainActor.run { core.taskStore }
            let origin = taskID == nil ? nil : try? await store.task(taskID ?? "")?.origin
            let caller = origin.flatMap { $0.hasPrefix("mcp:") ? "external:" + $0.dropFirst(4) : nil } ?? "cli"
            return await MainActor.run { RickTools.make(core.toolSystem, approver: core.approver, trace: ToolTrace(), taskID: taskID, caller: caller, askReads: true) }
        }
        var host = EngineHost(store: core.taskStore, approver: core.approver, audit: core.audit, skills: core.skillLibrary) { job in
            try await Self.prepare(job, core: core)
        }
        host.routines = RoutineStore(database: core.database)
        host.waits = core.waitStore
        host.waitProbe = WaitProbe(fetcher: core.toolSystem.fetcher)
        host.tools = tools
        host.agents = AgentCatalog.live(home: core.home, rick: CommandLineTool.helper)
        host.undo = { id in
            guard let journal = core.toolSystem.undo else { throw EngineError(.unsupported, "Undo is not available.") }
            return try await journal.undo(id, using: core.toolSystem)
        }
        host.installSkill = { url in
            let skill = try await core.skillLibrary.install(from: url)
            await core.refreshSkills()
            return skill.name
        }
        host.removeSkill = { name in try await core.removeSkill(name) }
        host.addMCP = { server in try await core.addMCP(server) }
        host.removeMCP = { name in try await core.removeMCP(name) }
        host.testMCP = { name in try await core.mcpTools(name) }
        host.doctor = { [awake] in
            await Self.checks(core) + [DoctorCheck("stay-awake", .ok, awake.since().map { "on since \($0.formatted(date: .omitted, time: .shortened)); the Mac will not idle-sleep" } ?? "off")]
        }
        host.stayAwake = { [awake] action in
            switch action {
            case .on(let seconds): try awake.on(seconds: seconds); RickLog.info("Stay-awake on for up to \(seconds) s.")
            case .off: awake.off(); RickLog.info("Stay-awake off.")
            case .status: break
            }
            return awake.since()
        }
        host.login = { await LoginItem.perform($0) }
        host.scriptsMayAnswer = { await MainActor.run { core.settingsFile.value.scriptsMayAnswerApprovals } }
        host.quit = { Task { @MainActor in NSApp.terminate(nil) } }
        host.version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let policy = PeerPolicy.sameTeam(identifiers: Self.clientIdentifiers)
        host.peers = policy.description
        engine = Engine(host: host)
        core.delegate = EngineTaskDelegate(engine: engine, store: core.taskStore)
        server = EngineServer(location: try SocketLocation.resolve(home: core.home), policy: policy, backend: engine)
    }

    /// Starts accepting clients, then reruns tasks the restart policy queued. Throws when another Rick already serves.
    func start() async throws {
        try server.start()
        core.backgroundTasks.start()
        await engine.resumeQueued()
        await engine.startScheduler()
        // Sleep, wake and a changed clock or zone are read from the clock at every tick; these only make the next check come at once.
        let nudge: @Sendable (Notification) -> Void = { [engine] _ in Task { await engine.tick() } }
        let workspace = NSWorkspace.shared.notificationCenter, center = NotificationCenter.default
        observers = [(workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil, using: nudge))]
            + [NSNotification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange].map { (center, center.addObserver(forName: $0, object: nil, queue: nil, using: nudge)) }
    }

    /// Leaves running tasks running in the store so they resume at the next launch.
    func stop() async {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        awake.off()
        server.stop()
        await engine.shutdown()
    }

    private static func prepare(_ job: TurnJob, core: RickCore) async throws -> PreparedTurn {
        core.refreshModelStatus()
        guard core.canChat else { throw ChatError.unavailable(core.modelStatus.detail) }
        core.skillReviewer.cancel()
        let local = core.deferredModel()
        let record = try? await core.taskStore.task(job.taskID)
        let background = record?.origin == TaskRecord.backgroundOrigin
        let question = background ? QuestionBox() : nil
        let kit = await core.turnKit(local: local.backend, localSeesImages: local.seesImages, model: job.model, messages: job.history + [.user(job.prompt)],
                                     turnContext: [RickTools.nowLine(now: .now, calendar: core.toolSystem.calendar), background ? backgroundNote : ""].filter { !$0.isEmpty }.joined(separator: "\n"),
                                     userWords: job.userWords, intentWords: background && job.userWords.isEmpty ? record?.goal : nil, taskID: job.taskID, caller: background ? "task" : job.storedPrompt ? "routine" : "cli", readOnly: DesktopRequestPolicy.requiresReadOnly(job.userWords), waits: core.waitStore, asksUser: question,
                                     notes: await core.memoryNote(matching: job.userWords, contextTokens: local.backend.contextSize), stop: job.stop)
        var request = kit.request
        request.budget = job.budget ?? request.budget
        let fits = kit.fits, steer = job.steer, trace = kit.trace
        let routed = await core.routed(request, local: local.backend, localSeesImages: local.seesImages, choice: job.model, adapt: fits.adapt) {
            FoundationChatModel(backend: $0, tools: RecoveringTools.wrap(fits.fit(window: $0.contextSize).tools), trace: trace, steer: steer)
        }
        let model = AnswerNoted(base: routed.model) { await core.answer(of: routed.model, local: local.backend) }
        return PreparedTurn(model: model, request: routed.request, cleanup: {
            await kit.computer.finish()
        }, reviewed: { turn in
            guard let backend = await core.reviewBackend(remote: kit.remote, local: local.backend) else { return }
            await core.skillReviewer.schedule(turn, end: .complete, backend: backend)
        }, question: question)
    }

    private static let backgroundNote = "You run in the background for a user who is chatting. No one sees your steps. Finish with a short report. If you truly need an answer, call ask_user."

    private static func checks(_ core: RickCore) async -> [DoctorCheck] {
        let model = core.modelStatus
        let permissions = ComputerPermissions.current
        let identity = ComputerAppIdentity.current
        let driverBundled = ComputerDriverDiagnostics.isBundled
        let snapshot = await core.probes.refresh()
        let findings = ProbeSnapshot.findings(snapshot)
        let probes = ProbeFinding.Group.allCases.map { group -> DoctorCheck in
            let items = findings.filter { $0.group == group }
            let detail = group == .apps ? items.map(\.detail).joined(separator: " ") : items.map { "\($0.name) \($0.state.word)" }.joined(separator: ", ")
            return DoctorCheck("probe \(group.rawValue)", items.allSatisfy { $0.state == .ok || $0.state == .absent } ? .ok : .warn, detail)
        }
        var states: [String: MCPDependencyStatus] = [:]
        for server in core.mcpServers { states[server.name] = await core.mcp.status(of: server.name) }
        let tools = RickTools.make(core.toolSystem, approver: core.approver, trace: ToolTrace())
        let blocked = CapabilityCatalog(tools: tools, skills: core.enabledSkills, servers: states, snapshot: snapshot).entries
            .filter { !$0.status.isReady && [.tool, .skill, .mcp].contains($0.kind) }
        let driverProbe = driverBundled ? await ComputerDriverDiagnostics.check() : "skipped: the driver is not bundled"
        let driverReady = driverBundled && !driverProbe.contains("failed") && !driverProbe.contains("disagree")
        return [
            DoctorCheck("model", core.canChat ? .ok : .fail, core.canChat ? core.modelName : model.detail),
            DoctorCheck("accessibility", permissions.accessibility ? .ok : .warn, permissions.accessibility ? "granted to Rick" : "not granted: computer control is off"),
            DoctorCheck("screen", permissions.screenRecording ? .ok : .warn, permissions.screenRecording ? "granted to Rick" : "not granted: screen reading is off"),
            DoctorCheck("signing", identity.adHoc == false ? .ok : .warn, "\(identity.signingSummary) Running copy: \(identity.path)"),
            DoctorCheck("computer driver", driverBundled ? .ok : .warn, driverBundled ? "bundled" : "not bundled: background computer control is off. Rebuild Rick with prepare-cua-driver.sh"),
            DoctorCheck("driver probe", driverReady ? .ok : .warn, driverProbe.replacingOccurrences(of: "\n", with: " ")),
            DoctorCheck("capabilities", blocked.isEmpty ? .ok : .warn, blocked.isEmpty ? "nothing is known to be blocked" : blocked.map { "\($0.name): \($0.status.reason ?? "unavailable")" }.joined(separator: "; ")),
            DoctorCheck("login", .ok, await LoginItem.perform(.status))
        ] + probes
    }
}

/// Writes the model that answers into the task once it is known, and again if a fallback changes it, as `recordAnswer` does for a chat message.
private struct AnswerNoted: ChatModel {
    let base: any ChatModel
    let answer: @Sendable () async -> (model: String, provider: String)?

    func finished() async { await base.finished() }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var noted: (model: String, provider: String)?
                func note() async {
                    guard let now = await answer(), now != noted ?? ("", "") else { return }
                    noted = now
                    continuation.yield(.answered(model: now.model, provider: now.provider))
                }
                do {
                    for try await event in base.stream(request) { await note(); continuation.yield(event) }
                    await note()
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
