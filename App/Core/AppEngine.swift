import AppKit
import FoundationModels
import RChat
import RComputer
import RHome
import REngine
import RMCP
import RModels
import RSources
import RStore
import RTools

/// The engine inside Rick.app. The Notch and the `rick` command are both clients of the same tasks, approvals and events.
@MainActor
final class AppEngine {
    static let clientIdentifiers = ["com.katipally.rick", "com.katipally.rick.cli", "rick"]
    static let keeperIdentifiers = ["com.katipally.rick.keeper"]
    /// What the model reads when computer use hits a locked screen. `wait_until` resumes the turn's task when the Mac unlocks.
    nonisolated static let lockedLine = "The Mac is locked. Tell the user: the Mac is locked; unlock it or I'll do it when you're back. Then park the work with wait_until screen_unlocked and end your reply."
    let engine: Engine
    private let core: RickCore
    private let server: EngineServer
    private let awake = StayAwake()
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private var networkReturns: Task<Void, Never>?

    init(core: RickCore, policy: PeerPolicy, keeper: (hub: KeeperHub, policy: PeerPolicy)? = nil) throws {
        self.core = core
        let tools: @Sendable (TaskID?) async -> [any Tool] = { taskID in
            // A task started by `rick mcp serve` has the origin `mcp:NAME`; its audit rows say who asked.
            let store = await MainActor.run { core.taskStore }
            let origin = taskID == nil ? nil : try? await store.task(taskID ?? "")?.origin
            let caller = origin.flatMap { $0.hasPrefix("mcp:") ? "external:" + $0.dropFirst(4) : nil } ?? "cli"
            return await core.externalTools(taskID: taskID, caller: caller)
        }
        var host = EngineHost(store: core.taskStore, approver: core.approver, audit: core.audit, skills: core.skillLibrary) { try await core.prepareTurn($0) }
        host.runner = core.runner
        host.skillEnabled = { name in await MainActor.run { core.enabledSkills.contains { $0.name == name } } }
        host.routines = core.routineStore
        host.routineFiles = core.routineFiles
        host.stepRuns = StepRunStore(database: core.database)
        host.heartbeatStore = HeartbeatStore(database: core.database)
        host.stepModel = { choice in await core.stepModel(choice) }
        host.waits = core.waitStore
        host.fireReminders = { due, now in await core.fireReminders(due, now) }
        host.followUpResumed = { id, note in await core.followUpResumed(id, note) }
        host.routineBlocked = { routine, asked in await core.routineBlocked(routine, asked) }
        host.fanOutLimit = { await core.fanOutLimit }
        host.modelOffline = { await core.modelOffline }
        host.home = core.home
        host.goalGate = { await MainActor.run { core.proactive.workHold().map { $0 == .quietHours ? RunSkip.quietHours : .notIdle } } }
        host.scheduleWake = { _ = await WakeScheduler.shared.schedule($0) }
        host.confirmSlot = { routine, slot in await core.phone?.confirmSlot(routine: routine, slot: slot) ?? true }
        host.longJobMinutes = { await core.settingsFile.value.longJobMinutes }
        AgentProfiles.open(home: core.home)
        host.crewBackend = { await core.crewBackend() }
        host.waitProbe = WaitProbe(fetcher: core.toolSystem.fetcher)
        host.routineProbe = RoutineProbe(personal: { await core.sources })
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
        host.routes = core.routes
        host.addMCP = { server in try await core.addMCP(server) }
        host.removeMCP = { name in try await core.removeMCP(name) }
        host.testMCP = { name in try await core.mcpTools(name) }
        host.doctor = { [awake] in
            await Self.checks(core) + [DoctorCheck("stay-awake", .ok, awake.since().map { "on since \($0.formatted(date: .omitted, time: .shortened)); the Mac will not idle-sleep" } ?? "off")]
        }
        host.stayAwake = { [awake] action in
            do {
                switch action {
                case .on(let seconds): try awake.on(seconds: seconds); RickLog.info("Stay-awake on for up to \(seconds) s.")
                case .off: awake.off(); RickLog.info("Stay-awake off.")
                case .status: break
                }
            } catch let error as PowerError {
                switch error {
                case .usage(let message): throw EngineError(.usage, message)
                case .refused(let message): throw EngineError(.unavailable, message)
                }
            }
            return awake.since()
        }
        host.login = { await LoginItem.perform($0) }
        host.scriptsMayAnswer = { await MainActor.run { core.settingsFile.value.scriptsMayAnswerApprovals } }
        host.quit = { Task { @MainActor in AppDelegate.requestQuit() } }
        host.stopEverything = { await core.stopEverything?() }
        host.version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        host.peers = policy.description
        DriverHost.shared.onLocked = { Self.lockedLine }
        engine = Engine(host: host)
        core.approveRoutine = { [engine] id in _ = try await engine.perform(.routineApprove(id: id)) }
        let delegate = EngineTaskDelegate(engine: engine, store: core.taskStore, waits: core.waitStore)
        core.delegate = delegate
        Task { [goals = core.goalStore] in await goals.stopRuns { task in try await delegate.stop(task) } }
        server = EngineServer(location: try SocketLocation.resolve(home: core.home), policy: policy, keeperPolicy: keeper?.policy, keeper: keeper?.hub, backend: engine)
        keeper?.hub.sender = { [server] seq, push in server.pushToKeeper(seq: seq, push) }
        core.onQuiesce { [weak self] in await self?.stop() }
    }

    /// Starts accepting clients, then reruns tasks the restart policy queued and starts the scheduler. Throws when another Rick already serves, before anything runs.
    /// Any other socket failure is thrown at the end instead, so routines and reminders still fire without clients.
    func start() async throws {
        var socketFailure: (any Error)?
        do { try server.start() } catch let error as EngineError where error.message == EngineServer.alreadyRunning { throw error } catch { socketFailure = error }
        core.backgroundTasks.start()
        await core.routineFiles.start(stopping: { [engine] task in _ = try await engine.perform(.stop(task: task)) })
        await engine.resumeQueued()
        await engine.startScheduler()
        // Sleep, wake and a changed clock or zone are read from the clock at every tick; these only make the next check come at once.
        let nudge: @Sendable (Notification) -> Void = { [engine] _ in Task { await engine.tick() } }
        let workspace = NSWorkspace.shared.notificationCenter, center = NotificationCenter.default
        observers = [(workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil, using: nudge))]
            + [NSNotification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange].map { (center, center.addObserver(forName: $0, object: nil, queue: nil, using: nudge)) }
            + ScreenAway.watch().map { (workspace, $0) }
        // Routines that came due while the model was offline run as soon as the network is back.
        networkReturns = Task { [engine] in for await _ in ModelRouter.networkReturns() { await engine.tick() } }
        if let socketFailure { throw socketFailure }
    }

    /// Leaves running tasks running in the store so they resume at the next launch.
    func stop() async {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        networkReturns?.cancel()
        awake.off()
        server.stop()
        await engine.shutdown()
    }

    /// Ends every task for good and lets the Mac sleep again. The engine's own stop; the app adds the rest in `core.stopEverything`.
    func stopAll() async {
        awake.off()
        await engine.stopAll()
    }

    /// Names the selected model and whether it can start. The key itself is never read here: `keyedProviders` only records that one exists.
    private static func routeCheck(_ core: RickCore) -> DoctorCheck {
        guard let selected = core.selectedModel else { return DoctorCheck("route", .fail, "no model selected") }
        if let blocker = core.modelBlocker { return DoctorCheck("route", .fail, "\(selected.name): \(blocker.message)") }
        return DoctorCheck("route", .ok, selected.name + (selected.provider.map { $0.keyRequired ? ": API key present" : ": server address set" } ?? ""))
    }

    /// Probing the Dock waits on another process, and reading the signing identity verifies the signature chain, which Security refuses to do on the main thread.
    @concurrent private static func computerFacts() async -> (permissions: ComputerPermissions, identity: ComputerAppIdentity) { (.current, .current) }

    private static func checks(_ core: RickCore) async -> [DoctorCheck] {
        let model = core.modelStatus
        let (permissions, identity) = await computerFacts()
        let snapshot = await core.probes.refresh()
        let findings = ProbeSnapshot.findings(snapshot)
        let probes = ProbeFinding.Group.allCases.map { group -> DoctorCheck in
            let items = findings.filter { $0.group == group }
            let detail = group == .apps ? items.map(\.detail).joined(separator: " ") : items.map { "\($0.name) \($0.state.word)" }.joined(separator: ", ")
            return DoctorCheck("probe \(group.rawValue)", items.allSatisfy { $0.state == .ok || $0.state == .absent } ? .ok : .warn, detail)
        }
        let states = await core.mcp.statuses(of: core.mcpServers.map(\.name))
        let tools = RickTools.make(core.toolSystem, approver: core.approver, trace: ToolTrace())
        let blocked = CapabilityCatalog(tools: tools, skills: core.enabledSkills, servers: states, snapshot: snapshot).entries
            .filter { !$0.status.isReady && [.tool, .skill, .mcp].contains($0.kind) }
        let driverProbe = await ComputerDriverDiagnostics.check()
        return [
            DoctorCheck("model", core.canChat ? .ok : .fail, core.canChat ? core.modelName : core.modelBlocker?.message ?? model.detail),
            routeCheck(core),
            DoctorCheck("accessibility", permissions.accessibility ? .ok : .warn, permissions.accessibility ? "granted to Rick" : "not granted: computer control is off"),
            DoctorCheck("screen", permissions.screenRecording ? .ok : .warn, permissions.screenRecording ? "granted to Rick" : "not granted: screen reading is off"),
            DoctorCheck("signing", identity.adHoc == false ? .ok : .warn, "\(identity.signingSummary) Running copy: \(identity.path)"),
            DoctorCheck("driver probe", driverProbe.hasPrefix("Computer driver check failed") ? .warn : .ok, driverProbe.replacingOccurrences(of: "\n", with: " ")),
            DoctorCheck("capabilities", blocked.isEmpty ? .ok : .warn, blocked.isEmpty ? "nothing is known to be blocked" : blocked.map { "\($0.name): \($0.status.reason ?? "unavailable")" }.joined(separator: "; ")),
            DoctorCheck("login", .ok, await LoginItem.perform(.status))
        ] + probes
    }
}
