import Foundation
import FoundationModels
import Observation
import RApps
import RChat
import RComputer
import REngine
import RHome
import RMCP
import RModels
import RSources
import RStore
import RTools
import os

/// The slices of settings that the sources and meetings services act on, so a write to anything else leaves them alone.
struct ServiceSettings: Equatable {
    let sources: SourcesSettings
    let meetings: [Int]

    init(_ settings: RickSettings) {
        sources = settings.sources
        meetings = [settings.meetingsEnabled ? 1 : 0, settings.meetingsRetentionDays]
    }
}

/// The slices of settings that the talk and dictation keys and the ambient listener act on, so a write to anything else leaves a live hold alone.
struct VoiceSettings: Equatable {
    let enabled: Bool
    let key: String
    let dictation: DictationSettings
    let handsFree: Bool
    let bargeIn: Bool

    init(_ settings: RickSettings) {
        enabled = settings.voiceEnabled
        key = settings.voiceKey
        dictation = settings.dictation
        handsFree = settings.handsFreeEnabled
        bargeIn = settings.bargeInEnabled
    }
}

@MainActor @Observable
final class RickCore {
    /// `SensitiveApps` reads the user's list from any thread, so it gets a copy that needs no main-actor hop.
    private nonisolated static let sensitiveMirror = OSAllocatedUnfairLock<[String]>(initialState: [])
    let database: RickDatabase
    let home: RickHome
    let settingsFile: ConfigFile<RickSettings>
    let mcpFile: ConfigFile<[MCPServerConfig]>
    let skillLibrary: SkillLibrary
    let approver: Approver
    let approvals = InlineApprovalPresenter()
    let cancelWindow = CancelWindow()
    let computerUse = ComputerUseStatus()
    let toolSystem: ToolSystem
    let cardSources: CardSources
    let mcp: MCPRegistry
    let taskJournal: AgentTaskJournal
    let taskStore: TaskStore
    let waitStore: WaitStore
    let routineStore: RoutineStore
    /// Set by the engine once it exists. Chat turns read it when they start, so a turn before then simply has no `task` tool.
    var delegate: (any TaskDelegating)? { didSet { backgroundTasks.delegate = delegate } }
    let backgroundTasks: BackgroundTasks
    /// What History > Tasks shows: delegated work sorted by what needs the person. Built on first use.
    @ObservationIgnored private(set) lazy var inbox = DelegateInbox(core: self)
    /// The one owner of unprompted nudges; the notch, Settings and the notification fallback only draw and drive it.
    let proactive: ProactiveCenter
    /// The memory block each turn read, until the chat takes it to show which memories shaped the reply.
    let turnMemory = TurnMemoryLog()
    /// What Memory > Lessons lists: rules kept from the person's corrections, one file each in `memory/lessons`.
    /// Counts what Rick learned or unlearned, so the Memory lists reload.
    var memoryChanges = 0
    @ObservationIgnored private(set) lazy var lessons = MemoryStore(directory: home.memory.appendingPathComponent(Lessons.folderName, isDirectory: true))
    /// Routes learned from verified runs, which Settings > Connections lists and `rick routes` reads.
    @ObservationIgnored private(set) lazy var routes = LearnedRoutes(file: home.routes)
    /// The app the person used before Rick, for a turn about the desktop. A test replaces it, since the front app of the machine running it is no part of what a turn builds.
    @ObservationIgnored var screenHint: @MainActor () -> String = { ScreenContextMonitor.shared.targetHint }
    /// Set once the app has built it, so the approval card can show the spoken exchange.
    var voiceApprovals: VoiceApprovals?
    /// Set once the app has built it, so Settings can say what speaking over Rick is doing.
    var ambient: AmbientListener?
    /// Words the person corrected by hand after a dictation, offered in Settings to add to the dictionary.
    var dictationSuggestions: [String] = []
    /// Rick's voice for a walkthrough step, and its stop. Set once the app has built the speech output; nil until then.
    @ObservationIgnored var speakStep: (@MainActor @Sendable (String) async -> Void)?
    @ObservationIgnored var stopSpeakingStep: (@MainActor @Sendable () -> Void)?
    let audit: AuditStore
    private let onDeviceGate: OnDeviceGate
    let voiceModel: NeuralVoiceModel
    private(set) var skillCatalog: [RickSkill] = []
    /// Runs a turn for every surface, so a conversation continued from the Notch or the command line sees the other's messages.
    @ObservationIgnored private(set) lazy var runner: TurnRunner = {
        let made = TurnRunner(store: taskStore, waits: waitStore) { [unowned self] job in try await self.prepareTurn(job) }
        made.whenTaskEnds { [approver] id in await approver.endTask(id) }
        return made
    }()
    @ObservationIgnored private(set) lazy var skillReviewer = SkillReviewer(library: skillLibrary) { [unowned self] in await refreshSkills() }
    @ObservationIgnored private let appMapDefaults: [AppMap]
    @ObservationIgnored private(set) lazy var appConnector = AppConnector(store: AppMapStore(directory: home.apps, defaults: appMapDefaults)) { [unowned self] url, progress in try await designAppCLI(at: url, progress: progress) }
    private(set) var mcpStatus: [String: MCPTestStatus] = [:]
    private(set) var dependencyStatus: [String: MCPDependencyStatus] = [:]
    var extensionError: String?
    let consent = ConsentLedger()
    let routeHealth = RouteHealth()
    let probes = CapabilityProbes()
    /// Providers that have a key in the Keychain, for Settings and for every route plan, which asks once per hop: a Keychain read costs 1 to 30 ms. The key itself is never held here.
    private(set) var keyedProviders: Set<CloudProvider> = []
    /// Counts saves and deletes of keys here, so a read of the Keychain that began before one never overwrites it.
    @ObservationIgnored private var keyChanges = 0
    private(set) var modelStatus = AppleSystemModel.status
    private var sessionWarmTask: Task<Void, Never>?
    /// The front app's line, read by `warmForTurn` for the app with this pid.
    @ObservationIgnored private var warming: Task<Void, Never>?
    @ObservationIgnored var frontRead: (line: Task<String, Never>, pid: pid_t, at: ContinuousClock.Instant)?
    @ObservationIgnored private var networkWatch: Task<Void, Never>?
    private(set) var modelName = "Apple on-device model"
    private(set) var supportsImages = false
    private(set) var contextSize: Int?
    var sessionGapMinutes: Int { settingsFile.value.sessionGapMinutes }
    var dayStartHour: Int { settingsFile.value.dayStartHour }
    static let maxReplyTokens = 512
    static let parkedModelIdle = Duration.seconds(10 * 60)
    var customInstructions: String { settingsFile.value.customInstructions }
    var disabledSkills: [String] { settingsFile.value.disabledSkills }
    var mcpServers: [MCPServerConfig] { mcpFile.value }
    var configError: String? { settingsFile.error ?? mcpFile.error ?? settingsFile.warning }
    var onSessionGapChange: ((_ minutes: Int, _ dayStartHour: Int) -> Void)?
    /// Work that has to finish before the data folder is erased, registered by whatever else writes into it: the engine, the chat.
    @ObservationIgnored private(set) var quiescers: [@MainActor () async -> Void] = []
    func onQuiesce(_ work: @escaping @MainActor () async -> Void) { quiescers.append(work) }
    var onVoiceChange: (() -> Void)?
    /// Surfaces reminders that came due, set by the app. The scheduler calls it once per reminder; nothing else tells the person a reminder is due, so this is the one place to route it through something else.
    @ObservationIgnored var fireReminders: @MainActor @Sendable ([Routine], Date) async -> Void = { _, _ in }
    /// A follow-up's time came and its task is about to continue with its note, set by the app so it can offer a draft when that turn ends.
    @ObservationIgnored var followUpResumed: @MainActor @Sendable (TaskID, String) async -> Void = { _, _ in }
    /// Stops everything Rick is doing, set by the app.
    @ObservationIgnored var stopEverything: (@MainActor () async -> Void)?
    /// The personal sources and the graph built from them, set by the app once their index opens. Nil when it could not.
    @ObservationIgnored var sources: SourcesService?
    var onSourcesChange: (() -> Void)?
    /// Set by the app once the meetings store opens; nil when it could not. Settings changes reach the service through `onMeetingsChange`.
    @ObservationIgnored var meetings: MeetingController?
    @ObservationIgnored var onMeetingsChange: (() -> Void)?
    @ObservationIgnored private var servicesSeen = ServiceSettings(RickSettings())
    @ObservationIgnored private var voiceSeen = VoiceSettings(RickSettings())
    /// What `chat_search` reads, set once the conversation store exists.
    @ObservationIgnored var chatSearch: (any ChatSearching)?
    var voiceEnabled: Bool { settingsFile.value.voiceEnabled }
    /// Voice is on and Rick's voice is installed, so a reply can be spoken. Otherwise replies show as text.
    var voiceReady: Bool { voiceEnabled && voiceModel.state == .installed }
    var autoOpenOnAnswer: Bool { settingsFile.value.autoOpenOnAnswer }
    var notifyTaskUpdates: Bool { settingsFile.value.notifyTaskUpdates }
    var memorySuggestions: Bool { settingsFile.value.memorySuggestions }
    var learnAutomatically: Bool { settingsFile.value.learnAutomatically }
    var voiceKey: PushToTalkKey { PushToTalkKey(rawValue: settingsFile.value.voiceKey) ?? .option }
    var dictation: DictationSettings { settingsFile.value.dictation }
    /// Whether a hand-edited settings file bound one key to both talking and dictation. Talking keeps it.
    var dictationKeyTaken: Bool { voiceEnabled && dictationKey?.conflicts(with: voiceKey) == true }
    /// What dictation runs on: `dictation`, off with no key or while its key is the one for talking.
    var dictationInEffect: DictationSettings { var effective = dictation; if dictationKeyTaken || dictationKey == nil { effective.enabled = false }; return effective }
    var dictationKey: PushToTalkKey? { PushToTalkKey(rawValue: dictation.key) }
    var canChat: Bool { modelStatus.isAvailable }
    var onboardingCompleted: Bool { settingsFile.value.onboardingCompleted }

    init(database: RickDatabase, home: RickHome, meetings: (any MeetingManaging)? = nil, onDeviceGate: OnDeviceGate = .shared, appMapDefaults: [AppMap] = AppMapStore.bundled) {
        self.database = database
        self.appMapDefaults = appMapDefaults
        self.onDeviceGate = onDeviceGate
        self.home = home
        voiceModel = NeuralVoiceModel(folder: home.models.appendingPathComponent("phonon", isDirectory: true))
        let tasks = TaskStore(database: database)
        taskStore = tasks
        let (waits, routines) = (WaitStore(database: database), RoutineStore(database: database))
        (waitStore, routineStore) = (waits, routines)
        backgroundTasks = BackgroundTasks(store: tasks)
        taskJournal = AgentTaskJournal(store: tasks)
        audit = AuditStore(database: database)
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        settingsFile = settings
        let initialSensitive = settings.value.sensitiveApps
        Self.sensitiveMirror.withLock { $0 = initialSensitive }
        SensitiveApps.useExtra { RickCore.sensitiveMirror.withLock { $0 } }
        proactive = ProactiveCenter(home: home, settings: { settings.value.proactive })
        mcp = MCPRegistry(browser: { await MCPWebAuth.session() }, elicit: { [approvals] request in await Self.answer(request, via: approvals) })
        approver = Approver(settings: settings, presenter: approvals, audit: audit, tasks: tasks)
        approver.cancelWindow = cancelWindow
        approver.keepGrants(in: home.data.appendingPathComponent("approval-grants.json"))
        var system = ToolSystem.live(rickHome: home, searchInsideFiles: { await MainActor.run { settings.value.searchInsideFiles } }, useRealProfile: { await MainActor.run { settings.value.browserUseRealProfile } },
                            allowedBrowsers: { await MainActor.run { settings.value.browserConsent.map(Set.init) } },
                            agreeToDownload: { [approver] card in try await approver.authorize(ApprovalRequest(tool: "browse", action: "download", summary: card, risk: .system, caller: "browser")) })
        system.cancelScheduled = { id in
            try await ScheduleService(waits: waits, routines: routines, tasks: tasks, taskID: nil).undo(id)
        }
        system.scheduler = ScheduleService(waits: waits, routines: routines, tasks: tasks, taskID: nil)
        system.extensionAllowed = { await MainActor.run { Set(settings.value.browserExtension) } }
        system.agreeToExtension = { [approver] card in try await approver.authorize(ApprovalRequest(tool: "browse", action: "own browser", summary: card, risk: .system, caller: "browser")) }
        system.meetings = meetings
        system.meetingAdmin = meetings
        system.meetingsEnabled = { await MainActor.run { settings.value.meetingsEnabled } }
        toolSystem = system
        do { try system.extensionBridge?.start() } catch { RickLog.error("Browser extension link: \(error.localizedDescription)") }
        cardSources = CardSources(system, tasks: tasks)
        mcpFile = ConfigFile(url: home.mcp, fallback: [], decode: MCPServerConfig.decodeFile, encode: MCPServerConfig.fileData)
        skillLibrary = SkillLibrary(directory: home.skills, builtins: DesktopWorkflows.skills + FeatureSkills.all)
        consent.replace(with: settings.value.cloudConsent)
        servicesSeen = ServiceSettings(settings.value)
        voiceSeen = VoiceSettings(settings.value)
        settingsFile.onChange = { [unowned self] settings in
            consent.replace(with: settings.cloudConsent)
            Self.sensitiveMirror.withLock { $0 = settings.sensitiveApps }
            FileSearch.apply(settings)
            onSessionGapChange?(settings.sessionGapMinutes, settings.dayStartHour)
            let voice = VoiceSettings(settings)
            if voice != voiceSeen { voiceSeen = voice; onVoiceChange?() }
            reachServices(settings)
            proactive.tick()
            if !settings.browserUseRealProfile { Task { do { try await toolSystem.browser?.revokeRealProfile() } catch { RickLog.error("Browser login copy: \(error.localizedDescription)") } } }
            applyRetention(settings)
        }
        mcpFile.onChange = { [unowned self] _ in Task { await mcp.configure(mcpServers); await refreshDependencyStatus() } }
        cardSources.readSettings(through: RickSelfControl(core: self))
    }
    /// Whether an approval belongs to a background task that is still running, so Stop and the end of a chat turn leave it for the person to answer.
    func keepsApproval(_ request: ApprovalRequest) -> Bool {
        guard let running = delegate?.running, !running.isEmpty else { return false }
        return [request.taskID, request.parentTaskID].contains { $0.map(running.contains) ?? false }
    }

    func load() async throws {
        do {
            let imported = try await taskJournal.importLegacy(from: home.data.appendingPathComponent("tasks", isDirectory: true))
            if imported > 0 { RickLog.notice("Imported \(imported) saved tasks") }
        } catch { RickLog.error("Could not import saved tasks: \(error.localizedDescription)") }
        try await taskJournal.recoverInterrupted()
        do { _ = try await taskStore.enforceRetention() } catch { RickLog.error("Could not prune old tasks: \(error.localizedDescription)") }
        settingsFile.start()
        applyRetention(settingsFile.value)
        pruneUnusedAttachments()
        FileSearch.apply(settingsFile.value)
        FoundationChatModel.keepParkedSession(for: Self.parkedModelIdle)
        keyedProviders = Self.readKeyedProviders()
        mcpFile.start()
        await mcp.configure(mcpServers)
        Task { _ = await probes.refresh() }
        await refreshSkills()
        onSessionGapChange?(sessionGapMinutes, dayStartHour)
        refreshModelStatus()
    }
    func refreshModelStatus() {
        let span = Perf.begin(.modelStatus)
        defer { Perf.end(span) }
        let status = AppleSystemModel.status
        // Reading the context size and name takes about 13 ms each on the main actor, and they change only with availability.
        if status != modelStatus || status.isAvailable && contextSize == nil {
            contextSize = status.isAvailable ? AppleSystemModel.contextSize : nil
            modelName = status.isAvailable ? AppleSystemModel.modelName : "Apple on-device model"
            supportsImages = status.isAvailable && AppleSystemModel.supportsImages
        }
        if status != modelStatus { modelStatus = status }
    }

    /// What a reply on this Mac would use: Apple's on-device model, whose window is known without loading anything.
    /// `backend.wasUsed` tells whether a turn ended up on it.
    /// The window comes from `refreshModelStatus`, which reads it only when availability changes: building the backend to learn it cost 20 ms of every turn, on the main actor.
    func deferredModel() -> (backend: DeferredBackend, seesImages: Bool) {
        let loaded = OSAllocatedUnfairLock<LocalBackend?>(initialState: nil)
        return (DeferredBackend(contextSize: contextSize ?? 0) {
            loaded.withLock { kept in
                if let kept { return kept }
                let made = LocalBackend.apple
                kept = made
                return made
            }
        }, supportsImages)
    }

    /// Loads the memory's embedding model and vectors, and reads the front app, ahead of the first turn. Call it whenever the person signals they are about to ask: the memory costs nothing after the first call, and the front read repeats only once it is stale or another app is in front.
    func warmForTurn() {
        if warming == nil {
            warming = Task { [weak self] in
                await self?.refreshKeyedProviders()
                self?.warming = nil
            }
            if let memory = toolSystem.memory { Task.detached(priority: .utility) { await memory.warm() } }
        }
        guard settingsFile.value.frontContext, let pid = FrontSnapshot.frontPID else { return }
        if let read = frontRead, read.pid == pid, .now - read.at < Self.frontFresh { return }
        frontRead?.line.cancel()
        frontRead = (Task { await FrontSnapshot.current()?.line ?? "" }, pid, .now)
    }

    /// How long a front read made ahead of a turn stays good. Measured: no.
    static let frontFresh = Duration.seconds(30)

    /// What the on-device session's prompt and tools are built from. One that has not changed since the last warm-up leaves that session as right as it was.
    private struct WarmStamp: Equatable {
        var settings: RickSettings
        var servers: [MCPServerConfig]
        var skills: [String]
        var apps: [AppMap]
        var keyed: Set<CloudProvider>
    }

    private var warmStamp: WarmStamp {
        WarmStamp(settings: settingsFile.value, servers: mcpServers, skills: enabledSkills.map(\.name), apps: appConnector.maps, keyed: keyedProviders)
    }
    @ObservationIgnored private var warmedFor: WarmStamp?
    /// How many warm-ups built a prompt and tools, for tests.
    @ObservationIgnored private(set) var sessionWarmBuilds = 0

    /// A typed turn runs as a recorded task with the wait store, which gives it the `wait` and `schedule` tools. `find_tools` names the tools a window defers, so a warm-up built without them parks a session no turn takes.
    private static let warmTaskID: TaskID = "t_warm"

    /// Warms Apple's on-device session for the panel that just opened, once the open animation has settled, at background priority.
    /// Only a route whose first message starts on this Mac has a session to warm, and one warm-up lasts until the settings, tools, skills or servers change, or the session is let go.
    /// `settled` returns once the panel stopped moving, and whether it is still open. Returns the warm-up task, or nil when there is nothing to do or one is already running.
    @discardableResult
    func prewarmSession(whenSettled settled: @escaping @MainActor () async -> Bool) -> Task<Void, Never>? {
        guard canChat, sessionWarmTask == nil, !FoundationChatModel.isRunning, onDeviceGate.isOpen else { return nil }
        let local = deferredModel()
        guard startsOnDevice(.init(tokens: 0, images: false), local: local.backend, localSeesImages: local.seesImages),
              warmedFor != warmStamp || !FoundationChatModel.holdsParkedSession else { return nil }
        sessionWarmTask = Task(priority: .utility) {
            defer { sessionWarmTask = nil }
            guard await settled() else { return }
            // The stamp holds the app maps, which load on first use: read before stamping, or the next open sees them as a change.
            _ = await appConnector.current()
            let stamp = warmStamp
            let read = Self.unread(window: local.backend.contextSize, snapshot: await probes.latest() ?? ProbeSnapshot())
            let kit = await turnKit(source: .notch, local: local.backend, localSeesImages: local.seesImages, messages: [], turnContext: "", userWords: "", taskID: Self.warmTaskID, waits: waitStore, gathered: read)
            defer { kit.computer.finish() }
            guard !Task.isCancelled else { return }
            sessionWarmBuilds += 1
            let fit = kit.fits.fit(window: local.backend.contextSize)
            await Self.warmSession(system: fit.system, tools: fit.tools)
            // Recorded even when the keeper refused (it warms once a minute): with the stamp unchanged, the next open builds again only once no session is parked.
            warmedFor = stamp
        }
        return sessionWarmTask
    }

    /// Reading Apple's context size takes about 13 ms and building a session takes a moment more, so neither runs on the main actor, where the panel draws.
    @concurrent private static func warmSession(system: String, tools: [any Tool]) async {
        FoundationChatModel.prewarm(backend: .apple, system: system, tools: RecoveringTools.wrap(tools))
    }

    /// The lines of the model chain that parse; one that names nothing is ignored.
    var modelChain: [ChainEntry] { settingsFile.value.modelChain.compactMap(ChainEntry.init(setting:)) }
    func setModelChain(_ chain: [ChainEntry]) throws {
        try settingsFile.update { $0.modelChain = chain.map(\.setting) }
        Task { await prefetchModels() }
    }
    /// Where a kind of side job runs; `same` when nothing is chosen.
    func auxChoice(_ slot: AuxSlot) -> HelperChoice { HelperChoice(setting: settingsFile.value.auxModels[slot.rawValue] ?? "same") }
    func setAux(_ slot: AuxSlot, _ choice: HelperChoice) throws { try settingsFile.update { $0.auxModels[slot.rawValue] = choice == .same ? nil : choice.setting } }
    func cloudModel(for provider: CloudProvider) -> String { settingsFile.value.cloudModels[provider.rawValue] ?? provider.defaultModel }
    func setCloudModel(_ id: String, for provider: CloudProvider) throws {
        try settingsFile.update { $0.cloudModels[provider.rawValue] = id }
        routeHealth.reset(.cloud(provider))
    }
    /// The thinking level for a provider's `rawValue`, or `local`.
    func reasoningEffort(for key: String) -> Effort { settingsFile.value.reasoningEffort[key].flatMap(Effort.init(rawValue:)) ?? .default }
    func setReasoningEffort(_ effort: Effort, for key: String) throws { try settingsFile.update { $0.reasoningEffort[key] = effort == .default ? nil : effort.rawValue } }
    /// `off`, `openai`, `google`, `openrouter` or `apple`.
    var imageOutput: String { settingsFile.value.imageOutput }
    func setImageOutput(_ output: String) throws { try settingsFile.update { $0.imageOutput = output } }
    /// The model chosen for an `imageOutput` value, or empty for that provider's default.
    func imageOutputModel(for output: String) -> String { settingsFile.value.imageOutputModels[output] ?? "" }
    func setImageOutputModel(_ id: String, for output: String) throws { try settingsFile.update { $0.imageOutputModels[output] = id.isEmpty ? nil : id } }
    /// The server address as the person typed it; only `custom` has one.
    func baseURL(for provider: CloudProvider) -> String { settingsFile.value.cloudBaseURLs[provider.rawValue] ?? "" }
    /// A different server is a different recipient: consent and the saved model id belonged to the old one. The key stays, since the person may reuse it.
    func setBaseURL(_ text: String, for provider: CloudProvider) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let moved = Self.origin(provider.baseURL(entered: baseURL(for: provider))) != Self.origin(provider.baseURL(entered: trimmed))
        try settingsFile.update {
            $0.cloudBaseURLs[provider.rawValue] = trimmed
            if moved { $0.cloudModels[provider.rawValue] = nil }
        }
        if moved { try setConsent(provider, granted: false) }
        routeHealth.reset(.cloud(provider))
        Task { await prefetchModels() }
    }
    private static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }
    /// Whether Settings has what the provider needs besides the person's OK: a key, or for a server that takes none, a valid address.
    func isConfigured(_ provider: CloudProvider) -> Bool {
        provider.keyRequired ? keyedProviders.contains(provider) : provider.baseURL(entered: baseURL(for: provider)) != nil
    }
    /// What the provider serves, for the model picker; its built-in names when the list cannot be read.
    func listedModels(_ provider: CloudProvider, refresh: Bool = false) async -> [ListedModel] {
        await router(choice: nil).listedModels(provider, refresh: refresh)
    }
    /// Reads the model lists a turn could need ahead of time, so the first message does not wait on them.
    func prefetchModels(retryingFailures: Bool = false) async { await router(choice: nil).prefetchModels(retryingFailures: retryingFailures) }
    /// Reads the lists again each time the network comes back, including those that could not be read while it was down.
    func watchNetwork() {
        guard networkWatch == nil else { return }
        networkWatch = Task { [weak self] in
            for await _ in ModelRouter.networkReturns() { await self?.prefetchModels(retryingFailures: true) }
        }
    }
    /// What the provider listed, and whether the provider gave it or these are built-in names.
    func listing(_ provider: CloudProvider, refresh: Bool = false) async -> ModelListing {
        await router(choice: nil).listing(provider, refresh: refresh)
    }
    /// Whether the provider's chosen model reads images, which is what lets it take the image input.
    func seesImages(_ provider: CloudProvider) -> Bool { router(choice: nil).seesImages(provider) }
    /// Whether the Helpers choice reads images, so the jobs that need them can use it.
    func helperReadsImages() -> Bool { router(choice: nil).helperReadsImages(auxChoice(.fast)) }
    func hasConsent(_ provider: CloudProvider) -> Bool { settingsFile.value.cloudConsent.contains(provider.rawValue) }
    /// Records the user's agreement, or withdraws it. Nothing goes to a provider while it is withdrawn.
    func setConsent(_ provider: CloudProvider, granted: Bool) throws { try setConsent(named: provider.rawValue, granted: granted) }
    var allowsPrivateCloud: Bool { settingsFile.value.cloudConsent.contains(ConsentLedger.privateCloudKey) }
    /// Lets Automatic and a failed provider fall back to Apple's Private Cloud Compute. Off until the user turns it on.
    func setPrivateCloud(allowed: Bool) throws { try setConsent(named: ConsentLedger.privateCloudKey, granted: allowed) }
    private func setConsent(named name: String, granted: Bool) throws {
        try settingsFile.update { $0.cloudConsent.removeAll { $0 == name }; if granted { $0.cloudConsent.append(name) } }
        consent.replace(with: settingsFile.value.cloudConsent)
    }
    /// Whether Rick may use the provider now: it has what it needs and the person agreed to send data to it.
    func isConnected(_ provider: CloudProvider) -> Bool { hasConsent(provider) && isConfigured(provider) }
    /// Saves the key and the person's OK in one step, so a failure leaves neither. A blank key is right only for a server that takes none.
    func connect(_ provider: CloudProvider, key: String) throws {
        try provider.connect(key: key) { try setConsent(provider, granted: $0) }
        if !key.allSatisfy(\.isWhitespace) { keyedProviders.insert(provider); keyChanges += 1 }
        routeHealth.reset(.cloud(provider))
        Task { await prefetchModels() }
    }
    func disconnect(_ provider: CloudProvider) throws {
        try provider.disconnect { try setConsent(provider, granted: $0) }
        keyedProviders.remove(provider)
        keyChanges += 1
    }
    /// Deletes every provider's key, as `disconnect` does for one. A refusal on one provider leaves its key, so the set is read from the Keychain again before the error is thrown.
    func forgetAllKeys() async throws {
        keyChanges += 1
        do { try CloudProvider.forgetAllKeys(); keyedProviders = [] }
        catch { await refreshKeyedProviders(); throw error }
    }
    private nonisolated static func readKeyedProviders() -> Set<CloudProvider> {
        Set(CloudProvider.allCases.filter { (try? CloudProvider.keychain.read($0.rawValue)) != nil })
    }
    /// Picks up a key added or removed outside Rick, off the main actor. A turn is about to start whenever `warmForTurn` runs, so the set is as old as the last time the person reached for Rick at most.
    func refreshKeyedProviders() async {
        let seen = keyChanges
        let found = await Task.detached(priority: .utility) { Self.readKeyedProviders() }.value
        guard keyChanges == seen, found != keyedProviders else { return }
        keyedProviders = found
    }
    /// The models an `imageOutput` value can draw with, or its built-in names when the provider's list cannot be read.
    func imageModels(for output: String, refresh: Bool = false) async -> [String] {
        guard let provider = ImageProvider(rawValue: output) else { return [] }
        return await ImageModelList.shared.models(for: provider, consent: consent, refresh: refresh)
    }

    /// The model for one turn: the first target the route allows, with the rest as honest fallbacks. Cloud targets get the larger reply
    /// budget a cloud model can use; the request is returned with it.
    /// `choice` is a `--model` from the command line: it goes first in the Settings chain for this turn and can name a provider's model, but consent and keys still apply.
    /// `slot` is `.voice` for a spoken turn, which puts that slot's model first. `machinePaced` is a turn no one waits on between rounds.
    func routed(_ request: ModelRequest, local: LocalBackend, choice: ModelArgument? = nil, build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, request: ModelRequest) {
        await routed(request, local: DeferredBackend(local), localSeesImages: local.supportsImages, choice: choice, build: build)
    }

    func routed(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil, slot: AuxSlot? = nil, machinePaced: Bool = false, adapt: @escaping @Sendable (Int, Bool, ModelRequest) -> ModelRequest = { $2 },
                build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, request: ModelRequest) {
        var router = self.router(choice: choice, slot: slot)
        router.machinePaced = machinePaced
        let plan = router.plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages)
        let made = await RoutedChatModel.make(plan: plan, router: router, local: local, adapt: adapt, build: build)
        var request = request
        if let first = plan.targets.first, first != .local, first != .apple { request.maxTokens = ModelRouter.cloudReplyTokens }
        return (made.model, request)
    }

    /// A slot's choice for one side job: its own backend, or nil when the job follows the chat's route. Read at each use, so a target that has gone down is skipped.
    /// `images` says the job reads pictures, which only a target that reads them may take.
    func helpers(slot: AuxSlot = .fast, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument?) -> @Sendable (_ images: Bool) async -> LocalBackend? {
        let router = router(choice: choice), helper = auxChoice(slot)
        return { await router.helperBackend(helper, images: $0, localWindow: local.contextSize, localSeesImages: localSeesImages) }
    }

    /// The tool results a fold of this turn's chat must leave out for the Helpers choice: those the chat route could not have sent to the helper's target.
    func summaryWithheld(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument?, slot: AuxSlot? = nil) -> Set<String> {
        let offMac = router(choice: choice, slot: slot).plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages).targets.filter(\.leavesMac).map(\.name)
        return auxChoice(.fast).summaryWithheld(chatOffMac: offMac)
    }

    /// Where the desktop worker, its checker, the screen reader and the skill review run: on the Helpers choice when it can take the job, else on the chat's route, read at each use so a target that has gone down moves the next one along.
    /// `remote` is the first target that is not this Mac, or nil when it lands here; `backend` is that with the on-device model behind it.
    func subAgents(local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument?, need: @escaping @Sendable () -> ModelRouter.Need) -> (backend: DeferredBackend, remote: @Sendable () async -> LocalBackend?) {
        let router = router(choice: choice), helped = helpers(local: local, localSeesImages: localSeesImages, choice: choice)
        let remote: @Sendable () async -> LocalBackend? = {
            if let backend = await helped(false) { return backend }
            return await router.remoteBackend(need(), localWindow: local.contextSize, localSeesImages: localSeesImages)
        }
        // The desktop worker and screen reader look at screenshots, so they follow the vision slot even when the chat message holds none, then the fast slot if it reads images.
        // A vision slot of `local` is Apple Intelligence, which only the chat route's image handling reaches.
        let seen = helpers(slot: .vision, local: local, localSeesImages: localSeesImages, choice: choice), visionLocal = auxChoice(.vision) == .local
        let screen: @Sendable () async -> LocalBackend? = {
            if let backend = await seen(true) { return backend }
            if !visionLocal, let backend = await helped(true) { return backend }
            var sized = need()
            sized.images = true
            return await router.remoteBackend(sized, localWindow: local.contextSize, localSeesImages: localSeesImages)
        }
        return (DeferredBackend(contextSize: local.contextSize) { if let backend = await screen() { backend } else { await local() } }, remote)
    }

    /// The backend a skill review runs on: the Helpers choice or the route's remote target, else the on-device model if this turn already used it. Nil otherwise, since a review is not worth waking a model for.
    func reviewBackend(remote: @Sendable () async -> LocalBackend?, local: DeferredBackend) async -> LocalBackend? {
        if let backend = await remote() { return backend }
        return local.wasUsed ? await local() : nil
    }

    func router(choice: ModelArgument?, slot: AuxSlot? = nil) -> ModelRouter {
        var chain = modelChain
        if let choice, let entry = ChainEntry(setting: choice.route + (choice.model.map { ":" + $0 } ?? "")) { chain.insert(entry, at: 0) }
        if let entry = slot.flatMap({ auxChoice($0).entry }) { chain.insert(entry, at: 0) }
        let keyed = keyedProviders
        var router = ModelRouter(chain: chain, consent: consent, health: routeHealth, models: settingsFile.value.cloudModels, baseURLs: settingsFile.value.cloudBaseURLs, hasKey: { keyed.contains($0) })
        router.efforts = settingsFile.value.reasoningEffort
        router.auxModels = settingsFile.value.auxModels
        return router
    }

    /// Whether adding the pictures `request` holds would leave its route as it is, so a picture nobody asked for never moves a turn to another model.
    func pictureKeepsRoute(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument?, slot: AuxSlot? = nil) -> Bool {
        let router = router(choice: choice, slot: slot), need = ModelRouter.Need(request)
        let seen = router.plan(need, localWindow: local.contextSize, localSeesImages: localSeesImages)
        return seen.refusal.isEmpty && seen.hops == router.plan(.init(tokens: need.tokens, images: false), localWindow: local.contextSize, localSeesImages: localSeesImages).hops
    }

    func startsOnDevice(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool) -> Bool {
        startsOnDevice(.init(request), local: local, localSeesImages: localSeesImages)
    }

    func startsOnDevice(_ need: ModelRouter.Need, local: DeferredBackend, localSeesImages: Bool) -> Bool {
        router(choice: nil).plan(need, localWindow: local.contextSize, localSeesImages: localSeesImages).targets.first == .local
    }

    /// The context window of the route's first target before the request exists, so what is sized to the window (memory) follows the model that will answer, not this Mac's.
    func primaryWindow(local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil, slot: AuxSlot? = nil) async -> Int {
        await router(choice: choice, slot: slot).firstWindow(local: local, localSeesImages: localSeesImages)
    }

    /// What answered a turn: the routed model's current target, or the local model once it has been used. Nil while nothing has started.
    /// After a fallback it is not what started first.
    func answer(of routed: RoutedChatModel?, local: DeferredBackend) -> (model: String, provider: String)? {
        var target = routed?.answeredBy
        if target == nil, local.wasUsed { target = .local }
        guard target == .local else { return routed?.recordedAnswer }
        return (AppleSystemModel.identifier, "apple-local")
    }

    func setVoice(enabled: Bool, key: PushToTalkKey) throws {
        if dictationKey?.conflicts(with: key) == true { throw KeyConflict(key: key) }
        try settingsFile.update { $0.voiceEnabled = enabled; $0.voiceKey = key.rawValue }
        onVoiceChange?()
    }

    /// Changes dictation settings. A key that matches the voice key is refused, so the two never fight over one press.
    func setDictation(_ change: (inout DictationSettings) -> Void) throws {
        var next = dictation
        change(&next)
        if let key = PushToTalkKey(rawValue: next.key), key.conflicts(with: voiceKey) { throw KeyConflict(key: key) }
        try settingsFile.update { $0.dictation = next }
        onVoiceChange?()
    }

    /// Installs Rick's voice when voice is on and it is not there, or could not start. Called at the first press of the voice key, so nothing downloads at launch or while voice is off.
    func prepareVoice() {
        guard voiceEnabled else { return }
        switch voiceModel.state {
        case .missing, .failed: voiceModel.download()
        case .downloading, .installed: break
        }
    }

    func setAutoOpenOnAnswer(_ enabled: Bool) throws { try settingsFile.update { $0.autoOpenOnAnswer = enabled } }
    func setNotifyTaskUpdates(_ enabled: Bool) throws { try settingsFile.update { $0.notifyTaskUpdates = enabled } }
    func setMemorySuggestions(_ enabled: Bool) throws { try settingsFile.update { $0.memorySuggestions = enabled } }
    func setLearnAutomatically(_ enabled: Bool) throws { try settingsFile.update { $0.learnAutomatically = enabled } }
    func completeOnboarding() throws { try settingsFile.update { $0.onboardingCompleted = true } }
    func setApprovalMode(_ mode: ApprovalMode) throws { try settingsFile.update { $0.approvalMode = mode } }
    func setSource(_ source: PersonalSource, on: Bool) throws { try settingsFile.update { $0.sources.set(source, on: on) } }
    func setSources(_ change: (inout SourcesSettings) -> Void) throws {
        try settingsFile.update { change(&$0.sources) }
        reachServices(settingsFile.value)
    }
    /// Tells the sources and meetings services only about what they act on changing.
    private func reachServices(_ latest: RickSettings) {
        let next = ServiceSettings(latest)
        let before = servicesSeen
        servicesSeen = next
        if next.sources != before.sources { onSourcesChange?() }
        if next.meetings != before.meetings { onMeetingsChange?() }
    }
    func setMeetingsEnabled(_ enabled: Bool) throws { try updateMeetings { $0.meetingsEnabled = enabled } }
    func setMeetingsRetentionDays(_ days: Int) throws { try updateMeetings { $0.meetingsRetentionDays = min(max(days, 1), 365) } }
    private func updateMeetings(_ change: (inout RickSettings) -> Void) throws {
        try settingsFile.update(change)
        reachServices(settingsFile.value)
    }
    func setProactive(_ change: (inout ProactiveSettings) -> Void) throws {
        try settingsFile.update { change(&$0.proactive) }
        proactive.tick()
    }
    func setAppControl(_ on: Bool) throws { try settingsFile.update { $0.appControl = on } }
    func setCancelWindow(_ on: Bool) throws { try settingsFile.update { $0.cancelWindow = on } }
    func setFrontContext(_ on: Bool) throws { try settingsFile.update { $0.frontContext = on } }
    func setSensitiveApps(_ ids: [String]) throws {
        try settingsFile.update { $0.sensitiveApps = ids }
        let ids = settingsFile.value.sensitiveApps
        Self.sensitiveMirror.withLock { $0 = ids }
    }
    func forgetPermission(_ key: String) throws { try settingsFile.update { $0.alwaysAllow.removeAll { $0 == key }; $0.neverAllow.removeAll { $0 == key } } }
    func forgetAllPermissions() throws { try settingsFile.update { $0.alwaysAllow = []; $0.neverAllow = [] } }
    func setSearchInsideFiles(_ enabled: Bool) throws { try settingsFile.update { $0.searchInsideFiles = enabled }; FileSearch.apply(settingsFile.value) }
    /// Consent to start Rick's browser from a copy of the user's browser logins. Turning it off deletes the copy.
    func setBrowserUseRealProfile(_ enabled: Bool) async throws {
        try settingsFile.update { $0.browserUseRealProfile = enabled }
        if !enabled { try await toolSystem.browser?.revokeRealProfile() }
    }

    /// The browsers whose logins may be copied: the user's choice, or the one Rick uses first when none was made.
    func consentedBrowsers(installed: [String]) -> Set<String> {
        settingsFile.value.browserConsent.map(Set.init) ?? Set(installed.prefix(1))
    }
    /// Withdrawing a browser deletes the login copy, which the next launch remakes from the browsers still agreed to.
    func setBrowserConsent(_ browser: String, granted: Bool, installed: [String]) async throws {
        var chosen = consentedBrowsers(installed: installed)
        if granted { chosen.insert(browser) } else { chosen.remove(browser) }
        try settingsFile.update { $0.browserConsent = chosen.sorted() }
        if !granted { try await toolSystem.browser?.revokeRealProfile() }
    }

    /// Lets Rick drive one browser's own window through its extension. Turning it off ends a session already on that browser.
    func setBrowserExtension(_ browser: String, allowed: Bool) async throws {
        try settingsFile.update { settings in
            settings.browserExtension.removeAll { $0 == browser }
            if allowed { settings.browserExtension.append(browser) }
        }
    }

    func setSessionGap(_ minutes: Int) async throws {
        try settingsFile.update { $0.sessionGapMinutes = minutes }
        onSessionGapChange?(minutes, dayStartHour)
    }
    func setDayStartHour(_ hour: Int) async throws {
        try settingsFile.update { $0.dayStartHour = hour }
        onSessionGapChange?(sessionGapMinutes, dayStartHour)
    }
    func setAuditRetentionDays(_ days: Int) async throws {
        try settingsFile.update { $0.auditRetentionDays = min(max(days, 1), 3650) }
        applyRetention(settingsFile.value)
    }
    func setUndoRetentionDays(_ days: Int) async throws {
        try settingsFile.update { $0.undoRetentionDays = min(max(days, 1), 3650) }
        applyRetention(settingsFile.value)
    }
    @ObservationIgnored private var appliedRetention: [Int] = []
    /// Hands the audit log and the undo journal their age limits and prunes at once, when either limit differs from the last ones applied. Row and entry count limits stay as built.
    private func applyRetention(_ settings: RickSettings) {
        let days = [settings.auditRetentionDays, settings.undoRetentionDays]
        guard days != appliedRetention else { return }
        appliedRetention = days
        Task {
            var rules = AuditRetention()
            rules.maxAge = TimeInterval(settings.auditRetentionDays) * 86_400
            await audit.setRetention(rules)
            do { _ = try await audit.enforceRetention() } catch { RickLog.error("Could not prune old audit rows: \(error.localizedDescription)") }
            await toolSystem.undo?.setMaxAge(TimeInterval(settings.undoRetentionDays) * 86_400)
        }
    }
    /// Saved images that nothing refers to any more, such as those of a turn that never saved. A file still named by a message or task stays.
    private func pruneUnusedAttachments() {
        let store = AttachmentStore(directory: home.attachments)
        Task.detached(priority: .userInitiated) { [database] in
            do { try await store.removeOrphans(from: database) } catch { RickLog.error("Could not remove unused attachments: \(error.localizedDescription)") }
        }
    }
    func setInstructions(_ text: String) async throws { try settingsFile.update { $0.customInstructions = text } }
    var enabledSkills: [RickSkill] { skillCatalog.filter { !disabledSkills.contains($0.name) } }
    func refreshSkills() async {
        do {
            skillCatalog = try await skillLibrary.list()
            let issues = try await skillLibrary.issues()
            extensionError = issues.isEmpty ? nil : issues.prefix(5).joined(separator: "\n")
        }
        catch { extensionError = error.localizedDescription }
        await refreshDependencyStatus()
    }
    var skillServers: [String] { Array(Set(skillCatalog.flatMap { $0.mcp.map(\.server) })) }
    func refreshDependencyStatus() async { noteDependencyStatus(await mcp.statuses(of: skillServers)) }
    func noteDependencyStatus(_ found: [String: MCPDependencyStatus]) { if dependencyStatus != found { dependencyStatus = found } }
    func importSkill(_ url: URL) async throws { _ = try await skillLibrary.install(from: url); await refreshSkills() }
    func removeSkill(_ name: String) async throws {
        try await skillLibrary.remove(name: name)
        try settingsFile.update { $0.disabledSkills.removeAll { $0 == name } }
        await refreshSkills()
    }
    func setSkillEnabled(_ name: String, _ enabled: Bool) async throws {
        try settingsFile.update { $0.disabledSkills = $0.disabledSkills.filter { $0 != name } + (enabled ? [] : [name]) }
    }
    /// An MCP server's question as a card: what the person submits goes back checked, and closing it is a decline or a cancel.
    private static func answer(_ request: MCPElicitation, via approvals: InlineApprovalPresenter) async -> MCPElicitReply {
        switch await approvals.ask(request.prompt, check: { request.problem(with: $0) }) {
        case .submit(let values): (try? request.content(from: values)).map { .accept($0) } ?? .decline
        case .decline: .decline
        case .cancel: .cancel
        }
    }
    /// Sets the OAuth client the person registered by hand, or clears it with an empty ID. The secret is the Keychain name of one saved in Settings.
    func setMCPClient(_ name: String, id: String, secretName: String) async throws {
        guard var server = mcpServers.first(where: { $0.name == name }) else { return }
        server.clientID = id.trimmingCharacters(in: .whitespaces)
        server.clientSecret = server.clientID.isEmpty || secretName.isEmpty ? "" : "keychain:" + secretName.trimmingCharacters(in: .whitespaces)
        try server.validate()
        try await saveMCPs { servers in servers = servers.map { $0.name == name ? server : $0 } }
    }
    func addMCPs(_ json: String) async throws {
        let imported = try MCPServerConfig.importJSON(json)
        guard imported.allSatisfy({ server in !mcpServers.contains(where: { $0.name == server.name }) }) else {
            throw ChatError.invalidRequest("A server with this name already exists. Remove it before adding a replacement.")
        }
        try await saveMCPs { $0 += imported }
    }
    func addMCP(_ server: MCPServerConfig) async throws {
        try server.validate()
        guard !mcpServers.contains(where: { $0.name == server.name }) else { throw ChatError.invalidRequest("A server named \(server.name) already exists. Remove it first.") }
        try await saveMCPs { $0.append(server) }
    }
    /// Reconnects and lists what the server offers. No tool is called.
    func mcpTools(_ name: String) async throws -> [MCPToolInfo] {
        await mcp.disconnect(name)
        return try await mcp.tools(server: name)
    }
    func setMCPEnabled(_ name: String, _ enabled: Bool) async throws {
        try await saveMCPs { servers in
            for index in servers.indices where servers[index].name == name { servers[index].enabled = enabled }
        }
    }
    var mcpLiteralSecrets: [String] { MCPSecrets.literals(in: mcpServers) }
    /// Runs only from a button the person pressed, since it rewrites mcp.json.
    func moveMCPSecretsToKeychain() async throws {
        let migrated = try MCPSecrets.migrate(mcpServers)
        try await saveMCPs { servers in servers = servers.map { server in migrated.first { $0.name == server.name } ?? server } }
    }
    func signOutMCP(_ name: String) async throws { try await mcp.signOut(name); mcpStatus.removeValue(forKey: name) }
    func removeMCP(_ name: String) async throws { try await saveMCPs { $0.removeAll { $0.name == name } }; mcpStatus.removeValue(forKey: name) }
    /// The change runs on the file's freshly reloaded value, so a hand edit made since the last read is kept.
    private func saveMCPs(_ change: (inout [MCPServerConfig]) -> Void) async throws {
        try mcpFile.update(change)
        await mcp.configure(mcpServers)
        await refreshDependencyStatus()
    }
    func testMCP(_ name: String) async {
        mcpStatus[name] = .connecting
        await mcp.disconnect(name)
        do { mcpStatus[name] = .connected(tools: try await mcp.tools(server: name).count) }
        catch { mcpStatus[name] = .failed(error.localizedDescription) }
        await refreshDependencyStatus()
    }
}

/// What a turn asks of its route before it builds the prompt. They hold no main-actor state, so a turn runs them off the main actor.
extension ModelRouter {
    func firstWindow(local: DeferredBackend, localSeesImages: Bool) async -> Int {
        guard let first = plan(.init(tokens: 0, images: false), localWindow: local.contextSize, localSeesImages: localSeesImages).hops.first else { return local.contextSize }
        return await window(of: first, local: local.contextSize)
    }

    /// Reads the model list of the provider the chain starts with, so `windows` finds it remembered instead of waiting on the network after the prompt is built.
    func warm(local: DeferredBackend) async {
        if let entry = chain.first, case .cloud(let provider) = entry.route { _ = await window(of: Hop(.cloud(provider), model: entry.model), local: local.contextSize) }
    }

    /// The window of every target a turn could land on, the first target first, so each gets the tools and results sized for it.
    /// `offMac` names the targets, a fallback included, that answer off this Mac; empty when none do.
    /// `enforces` says, per target, whether its model family gets the prompt text that makes it act instead of promising to.
    func windows(for request: ModelRequest, local: DeferredBackend, localSeesImages: Bool) async -> (windows: [Int], enforces: [Bool], offMac: [String]) {
        let plan = plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages)
        // Each cloud target may read its provider's model list, so they are read together and returned in the plan's order.
        let windows = await withTaskGroup(of: (Int, Int).self) { group in
            for (index, hop) in plan.hops.enumerated() { group.addTask { (index, await window(of: hop, local: local.contextSize)) } }
            var windows = [Int](repeating: 0, count: plan.hops.count)
            for await (index, window) in group { windows[index] = window }
            return windows
        }
        let enforces = plan.hops.map { hop in recorded(hop).map { SystemPrompt.enforcesToolUse(provider: $0.provider, model: $0.model) } ?? true }
        return (windows, enforces, plan.targets.filter(\.leavesMac).map(\.name))
    }
}
