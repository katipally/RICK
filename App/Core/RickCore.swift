import Foundation
import FoundationModels
import Observation
import RApps
import RBrowser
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

/// What the last test of the selected model found. A new selection starts untested.
enum ModelCheck: Equatable {
    case untested, testing, passed, failed(ModelFailure)
}

/// The slice of settings that the sources service acts on, so a write to anything else leaves it alone.
struct ServiceSettings: Equatable {
    let sources: SourcesSettings

    init(_ settings: RickSettings) {
        sources = settings.sources
    }
}

/// The slices of settings that the talk key acts on, so a write to anything else leaves a live hold alone.
struct VoiceSettings: Equatable {
    let enabled: Bool
    let key: String

    init(_ settings: RickSettings) {
        enabled = settings.voiceEnabled
        key = settings.voiceKey
    }
}

@MainActor @Observable
final class RickCore {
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
    /// Reminders, timers, follow-ups and watches.
    let agendaStore: AgendaStore
    /// Dollars spent this month, in all, on background work and per watch.
    let spend: SpendLedger
    /// Set by Continue after a chat stopped at the monthly spending limit: the next chat turn may run past it.
    @ObservationIgnored var spendPass = false
    /// The copies in ~/.rick/backups, newest first, as Settings lists them.
    private(set) var backups: [Backup.Entry] = []
    private(set) var backingUp = false
    @ObservationIgnored private var upkeep: Task<Void, Never>?
    /// Set by the engine once it exists. Chat turns read it when they start, so a turn before then simply has no `task` tool.
    var delegate: (any TaskDelegating)? { didSet { backgroundTasks.delegate = delegate } }
    let backgroundTasks: BackgroundTasks
    /// What History > Tasks shows: delegated work sorted by what needs the person. Built on first use.
    @ObservationIgnored private(set) lazy var inbox = DelegateInbox(core: self)
    /// The one owner of unprompted nudges; the notch, Settings and the notification fallback only draw and drive it.
    let proactive: ProactiveCenter
    /// The memory block each turn read, until the chat takes it to show which memories shaped the reply.
    let turnMemory = TurnMemoryLog()
    /// The chat's reflect pass, set by the chat once it builds it, so a fold in a long chat can start a pass.
    @ObservationIgnored weak var memoryPass: MemorySuggester?
    /// What Memory > Lessons lists: rules kept from the person's corrections, one file each in `memory/lessons`.
    /// Counts what Rick learned or unlearned, so the Memory lists reload.
    var memoryChanges = 0
    @ObservationIgnored private var memorySignalPending = false
    @ObservationIgnored private(set) lazy var lessons = MemoryStore(directory: home.memory.appendingPathComponent(Lessons.folderName, isDirectory: true))
    /// Routes learned from verified runs, which Settings > Connections lists and `rick routes` reads.
    @ObservationIgnored private(set) lazy var routes = LearnedRoutes(file: home.routes)
    /// The tokens the selected model used today, which every turn's allowance and Settings > Usage read.
    @ObservationIgnored private(set) lazy var usage = TokenLedger(url: home.usage)
    /// The tokens background learning used today, held to the unattended limit.
    @ObservationIgnored private(set) lazy var backgroundUsage = TokenLedger(url: home.backgroundUsage)
    /// Whether this Mac has a network path. Only a model that needs the network cares (`modelOffline`); speech and local tools work without it.
    private(set) var online = true
    /// The app the person used before Rick, for a turn about the desktop. A test replaces it, since the front app of the machine running it is no part of what a turn builds.
    @ObservationIgnored var screenHint: @MainActor () -> String = { ScreenContextMonitor.shared.targetHint }
    /// Set once the app has built it, so the approval card can show the spoken exchange.
    var voiceApprovals: VoiceApprovals?
    var phone: PhoneService?
    /// Rick's voice for a walkthrough step, and its stop. Set once the app has built the speech output; nil until then.
    @ObservationIgnored var speakStep: (@MainActor @Sendable (String) async -> Void)?
    @ObservationIgnored var stopSpeakingStep: (@MainActor @Sendable () -> Void)?
    let audit: AuditStore
    private let onDeviceGate: OnDeviceGate
    let voiceModel: NeuralVoiceModel
    private(set) var skillCatalog: [RickSkill] = []
    /// Runs a turn for every surface, so a conversation continued from the Notch or the command line sees the other's messages.
    @ObservationIgnored private(set) lazy var runner: TurnRunner = {
        runnerMade = true
        let made = TurnRunner(store: taskStore, waits: waitStore, spend: spend, prices: home.prices) { [unowned self] job in try await self.prepareTurn(job) }
        made.whenTaskEnds { [approver] id in await approver.endTask(id) }
        made.whenFolded { [weak self] _ in await MainActor.run { self?.memoryPass?.folded() } }
        return made
    }()
    @ObservationIgnored private var runnerMade = false
    @ObservationIgnored private var memoryPressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private(set) lazy var skillReviewer = SkillReviewer(library: skillLibrary) { [unowned self] in await refreshSkills() }
    @ObservationIgnored private let appMapDefaults: [AppMap]
    @ObservationIgnored private(set) lazy var appConnector = AppConnector(store: AppMapStore(directory: home.apps, defaults: appMapDefaults)) { [unowned self] url, progress in try await designAppCLI(at: url, progress: progress) }
    private(set) var mcpStatus: [String: MCPTestStatus] = [:]
    private(set) var dependencyStatus: [String: MCPDependencyStatus] = [:]
    var extensionError: String?
    let consent = ConsentLedger()
    let probes = CapabilityProbes()
    /// Providers that have a key in the Keychain, for Settings and for every route plan, which asks once per hop: a Keychain read costs 1 to 30 ms. The key itself is never held here.
    private(set) var keyedProviders: Set<CloudProvider> = []
    @ObservationIgnored private var keyRead: Task<Void, Never>?
    private(set) var keysPending = false
    /// Counts saves and deletes of keys here, so a read of the Keychain that began before one never overwrites it.
    @ObservationIgnored private var keyChanges = 0
    private(set) var modelStatus = AppleSystemModel.status
    private var sessionWarmTask: Task<Void, Never>?
    /// The front app's line, read by `warmForTurn` for the app with this pid.
    @ObservationIgnored private var warming: Task<Void, Never>?
    @ObservationIgnored var frontRead: (line: Task<String, Never>, pid: pid_t, at: ContinuousClock.Instant)?
    /// What the newest chat turn handed the model from the screen, nil when nothing; the pill shows an eye for it.
    var sharedContext: SharedContext?
    @ObservationIgnored private var networkWatch: Task<Void, Never>?
    @ObservationIgnored private var onlineWatch: Task<Void, Never>?
    private var appleContextSize: Int?
    private var appleSupportsImages = false
    /// What the selected model can do, or nil with none selected. Read from the provider's model list, so it is set once that arrives.
    private(set) var capabilities: ModelCapabilities?
    private(set) var modelCheck = ModelCheck.untested
    var modelName: String { selectedModel?.name ?? String(localized: "No model selected") }
    var supportsImages: Bool { capabilities?.vision ?? false }
    var contextSize: Int? { capabilities?.window }
    static let maxReplyTokens = 512
    static let parkedModelIdle = Duration.seconds(10 * 60)
    var customInstructions: String { settingsFile.value.customInstructions }
    var disabledSkills: [String] { settingsFile.value.disabledSkills }
    var mcpServers: [MCPServerConfig] { mcpFile.value }
    var configError: String? { settingsFile.error ?? mcpFile.error ?? settingsFile.warning }
    /// Work that has to finish before the data folder is erased, registered by whatever else writes into it: the engine, the chat.
    @ObservationIgnored private(set) var quiescers: [@MainActor () async -> Void] = []
    func onQuiesce(_ work: @escaping @MainActor () async -> Void) { quiescers.append(work) }
    var onVoiceChange: (() -> Void)?
    /// Surfaces reminders that came due, set by the app. The scheduler calls it once per reminder; nothing else tells the person a reminder is due, so this is the one place to route it through something else.
    @ObservationIgnored var fireReminders: @MainActor @Sendable ([AgendaItem], Date) async -> Void = { _, _ in }
    /// A follow-up's time came and its task is about to continue with its note, set by the app so it can offer a draft when that turn ends.
    @ObservationIgnored var followUpResumed: @MainActor @Sendable (TaskID, String) async -> Void = { _, _ in }
    /// Stops everything Rick is doing, set by the app.
    @ObservationIgnored var stopEverything: (@MainActor () async -> Void)?
    /// Stops the chat turn recorded as this task, set by the app. False when no chat turn with that id is running.
    @ObservationIgnored var stopChatTurn: (@MainActor (TaskID) -> Bool)?
    /// The personal sources and the graph built from them, set by the app once their index opens. Nil when it could not.
    @ObservationIgnored var sources: SourcesService?
    /// Draft a reply and proofread the selection, in the app the person is using. Set once voice exists, since it speaks through the pill.
    @ObservationIgnored var writing: WritingHelp?
    var onSourcesChange: (() -> Void)?
    /// Set by the app once attention starts; told of every settings change so the switches take effect at once.
    @ObservationIgnored var onAttentionChange: (@MainActor () -> Void)?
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
    /// The one model the person picked, or nil while none is.
    var selectedModel: SelectedModel? { settingsFile.value.model.flatMap(SelectedModel.init(setting:)) }
    /// Why the selected model cannot take a message now, or nil. Chat depends on this model and on nothing else.
    var modelBlocker: ModelFailure? {
        if selectedModel == .apple { return modelStatus.isAvailable ? nil : .notReady(modelStatus.detail) }
        return keysPending ? nil : router().blocker() // the launch Keychain read is still landing; prepareTurn waits for it before judging
    }
    var canChat: Bool { modelBlocker == nil }
    /// The selected model needs the network and there is none. The model on this Mac, speech and local tools carry on.
    var modelOffline: Bool { modelBlocker?.kind == .offline }
    var onboardingCompleted: Bool { settingsFile.value.onboardingCompleted }

    init(database: RickDatabase, home: RickHome, onDeviceGate: OnDeviceGate = .shared, appMapDefaults: [AppMap] = AppMapStore.bundled) {
        self.database = database
        self.appMapDefaults = appMapDefaults
        self.onDeviceGate = onDeviceGate
        self.home = home
        voiceModel = NeuralVoiceModel(folder: home.models.appendingPathComponent("phonon", isDirectory: true))
        let tasks = TaskStore(database: database)
        taskStore = tasks
        let (waits, agenda) = (WaitStore(database: database), AgendaStore(writer: database.writer))
        (waitStore, agendaStore) = (waits, agenda)
        spend = SpendLedger(url: home.spend)
        backgroundTasks = BackgroundTasks(store: tasks)
        taskJournal = AgentTaskJournal(store: tasks)
        audit = AuditStore(database: database)
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        settingsFile = settings
        proactive = ProactiveCenter(home: home, settings: { settings.value.proactive })
        mcp = MCPRegistry(browser: { await MCPWebAuth.session() }, elicit: { [approvals] request in await Self.answer(request, via: approvals) })
        approver = Approver(settings: settings, presenter: approvals, audit: audit, tasks: tasks)
        approver.cancelWindow = cancelWindow
        approver.keepGrants(in: home.data.appendingPathComponent("approval-grants.json"))
        var system = ToolSystem.live(rickHome: home, searchInsideFiles: { await MainActor.run { settings.value.searchInsideFiles } }, useRealProfile: { await MainActor.run { settings.value.browserUseRealProfile } },
                            allowedBrowsers: { await MainActor.run { settings.value.browserConsent.map(Set.init) } },
                            agreeToDownload: { [approver] card in try await approver.authorize(ApprovalRequest(tool: "browse", action: "download", summary: card, risk: .system, caller: "browser")) })
        system.cancelScheduled = { id in
            try await ScheduleService(waits: waits, agenda: agenda, tasks: tasks, taskID: nil).undo(id)
        }
        system.scheduler = ScheduleService(waits: waits, agenda: agenda, tasks: tasks, taskID: nil)
        system.search = WebSearch(online: { ModelRouter.isOnline })
        system.extensionAllowed = { await MainActor.run { Set(settings.value.browserExtension) } }
        let webKit = ToolSystem.webKitBrowser(rickHome: home)
        webKit.onHandoff = { [weak webKit] _ in if let webKit { BrowserWindow.shared.show(webKit) } }
        system.webKit = webKit
        system.browserData = BrowserDataStore(database: database)
        system.browserEngine = { await MainActor.run { settings.value.browserEngine } }
        system.agreeToExtension = { [approver] card in try await approver.authorize(ApprovalRequest(tool: "browse", action: "own browser", summary: card, risk: .system, caller: "browser")) }
        system.safari = SafariConnector()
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
            FileSearch.apply(settings)
            let voice = VoiceSettings(settings)
            if voice != voiceSeen { voiceSeen = voice; onVoiceChange?() }
            reachServices(settings)
            proactive.tick()
            if !settings.browserUseRealProfile { Task { do { try await toolSystem.browser?.revokeRealProfile() } catch { RickLog.error("Browser login copy: \(error.localizedDescription)") } } }
            applyRetention(settings)
            Keychain.syncsKeys = settings.phoneEnabled
        }
        mcpFile.onChange = { [unowned self] _ in Task { await mcp.configure(mcpServers); await refreshDependencyStatus() } }
        cardSources.readSettings(through: RickSelfControl(core: self))
    }
    /// Whether an approval belongs to a background task that is still running, so Stop and the end of a chat turn leave it for the person to answer.
    func keepsApproval(_ request: ApprovalRequest) -> Bool {
        guard let running = delegate?.running, !running.isEmpty else { return false }
        return [request.taskID, request.parentTaskID].contains { $0.map(running.contains) ?? false }
    }

    /// One bump after a burst of memory writes (a pass that learns many facts, Forget all), so the Memory lists reload once with everything in.
    private func signalMemoryChange() {
        guard !memorySignalPending else { return }
        memorySignalPending = true
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            memorySignalPending = false
            memoryChanges += 1
        }
    }

    func load() async throws {
        try await taskJournal.recoverInterrupted()
        do { _ = try await taskStore.enforceRetention() } catch { RickLog.error("Could not prune old tasks: \(error.localizedDescription)") }
        settingsFile.start()
        Keychain.syncsKeys = settingsFile.value.phoneEnabled
        if let safari = toolSystem.safari {
            // The tool list is built off the main actor, so the connector keeps its own copy of "Use my Safari".
            let edits = settingsFile.changes()
            safari.enabled = settingsFile.value.safariConnector
            BrowserWindow.shared.safari = (safari, { [settingsFile] in settingsFile.value.safariConnector })
            Task { [settingsFile] in for await _ in edits { safari.enabled = settingsFile.value.safariConnector } }
        }
        applyRetention(settingsFile.value)
        pruneUnusedAttachments()
        FileSearch.apply(settingsFile.value)
        FoundationChatModel.keepParkedSession(for: Self.parkedModelIdle)
        keysPending = true
        keyRead = Task { await refreshKeyedProviders(); keysPending = false }
        mcpFile.start()
        await mcp.configure(mcpServers)
        Task { _ = await probes.refresh() }
        let changed: @Sendable (String) -> Void = { [weak self] _ in Task { @MainActor in self?.signalMemoryChange() } }
        await toolSystem.memory?.whenChanged(changed)
        await lessons.whenChanged(changed)
        await refreshSkills()
        refreshModelStatus()
    }
    func refreshModelStatus() {
        let span = Perf.begin(.modelStatus)
        defer { Perf.end(span) }
        let status = AppleSystemModel.status
        // Reading the context size and name takes about 13 ms each on the main actor, and they change only with availability.
        if status != modelStatus || status.isAvailable && appleContextSize == nil {
            appleContextSize = status.isAvailable ? AppleSystemModel.contextSize : nil
            appleSupportsImages = status.isAvailable && AppleSystemModel.supportsImages
        }
        if selectedModel == .apple { capabilities = ModelCapabilities(window: appleContextSize ?? 0, vision: appleSupportsImages) }
        if status != modelStatus { modelStatus = status }
    }

    /// What a reply on this Mac would use: Apple's on-device model, whose window is known without loading anything.
    /// The window comes from `refreshModelStatus`, which reads it only when availability changes: building the backend to learn it cost 20 ms of every turn, on the main actor.
    func deferredModel() -> (backend: DeferredBackend, seesImages: Bool) {
        let loaded = OSAllocatedUnfairLock<LocalBackend?>(initialState: nil)
        return (DeferredBackend(contextSize: appleContextSize ?? 0) {
            loaded.withLock { kept in
                if let kept { return kept }
                let made = LocalBackend.apple
                kept = made
                return made
            }
        }, appleSupportsImages)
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

    /// A typed turn runs as a recorded task with the wait store, which gives it the `wait` and `schedule` tools. `find` names the tools a turn defers, so a warm-up built without them parks a session no turn takes.
    private static let warmTaskID: TaskID = "t_warm"

    /// Warms Apple's on-device session for the panel that just opened, once the open animation has settled, at background priority.
    /// Only Apple's on-device model as the selected model has a session to warm, and one warm-up lasts until the settings, tools, skills or servers change, or the session is let go.
    /// `settled` returns once the panel stopped moving, and whether it is still open. Returns the warm-up task, or nil when there is nothing to do or one is already running.
    @discardableResult
    func prewarmSession(whenSettled settled: @escaping @MainActor () async -> Bool) -> Task<Void, Never>? {
        guard selectedModel == .apple, canChat, sessionWarmTask == nil, !FoundationChatModel.isRunning, onDeviceGate.isOpen else { return nil }
        let local = deferredModel()
        guard warmedFor != warmStamp || !FoundationChatModel.holdsParkedSession else { return nil }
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
            await Self.warmSession(system: kit.request.system, tools: capabilities?.canUseTools == true ? kit.tools : [])
            // Recorded even when the keeper refused (it warms once a minute): with the stamp unchanged, the next open builds again only once no session is parked.
            warmedFor = stamp
        }
        return sessionWarmTask
    }

    /// Reading Apple's context size takes about 13 ms and building a session takes a moment more, so neither runs on the main actor, where the panel draws.
    @concurrent private static func warmSession(system: String, tools: [any Tool]) async {
        FoundationChatModel.prewarm(backend: .apple, system: system, tools: RecoveringTools.wrap(tools))
    }

    /// Picks the one model, or clears it with nil. Nothing else ever changes it.
    func setModel(_ model: SelectedModel?) throws {
        try settingsFile.update { $0.model = model?.setting }
        modelCheck = .untested
        capabilities = nil
        refreshModelStatus()
        Task { await prefetchModels() }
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
    /// A different server is a different recipient: consent and the selected model belonged to the old one. The key stays, since the person may reuse it.
    func setBaseURL(_ text: String, for provider: CloudProvider) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let moved = Self.origin(provider.baseURL(entered: baseURL(for: provider))) != Self.origin(provider.baseURL(entered: trimmed))
        try settingsFile.update {
            $0.cloudBaseURLs[provider.rawValue] = trimmed
            if moved, $0.model.flatMap(SelectedModel.init(setting:))?.provider == provider { $0.model = nil }
        }
        if moved { try setConsent(provider, granted: false) }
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
        await keysReady()
        return await router().listedModels(provider, refresh: refresh)
    }
    /// Reads the selected provider's model list ahead of time, so the first message does not wait on it, then what the selected model can do.
    func prefetchModels(retryingFailures: Bool = false) async {
        await keysReady()
        let router = router()
        await router.prefetchModels(retryingFailures: retryingFailures)
        let read = await router.capabilities(local: appleContextSize ?? 0, localSeesImages: appleSupportsImages)
        // A model picked while the list was loading owns `capabilities`; this read belongs to the one before it.
        if router.selection == selectedModel { capabilities = read }
    }
    deinit { networkWatch?.cancel(); onlineWatch?.cancel(); memoryPressure?.cancel() }
    /// Drops idle conversations under memory pressure. Skips the lazy runner while no turn has made it.
    func watchMemoryPressure() {
        guard memoryPressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { if let self, self.runnerMade { self.runner.trim() } }
        }
        source.activate()
        memoryPressure = source
    }
    /// Reads the lists again each time the network comes back, including those that could not be read while it was down.
    func watchNetwork() {
        guard networkWatch == nil else { return }
        networkWatch = Task { [weak self] in
            for await _ in ModelRouter.networkReturns() { await self?.prefetchModels(retryingFailures: true) }
        }
        onlineWatch = Task { [weak self] in
            for await online in ModelRouter.networkChanges() { self?.online = online }
        }
    }
    /// What the provider listed, and whether the provider gave it or these are built-in names.
    func listing(_ provider: CloudProvider, refresh: Bool = false) async -> ModelListing {
        await keysReady()
        return await router().listing(provider, refresh: refresh)
    }
    func hasConsent(_ provider: CloudProvider) -> Bool { settingsFile.value.cloudConsent.contains(provider.rawValue) }
    /// Records the user's agreement, or withdraws it. Nothing goes to a provider while it is withdrawn.
    func setConsent(_ provider: CloudProvider, granted: Bool) throws {
        try settingsFile.update { $0.cloudConsent.removeAll { $0 == provider.rawValue }; if granted { $0.cloudConsent.append(provider.rawValue) } }
        consent.replace(with: settingsFile.value.cloudConsent)
    }
    /// Whether Rick may use the provider now: it has what it needs and the person agreed to send data to it.
    func isConnected(_ provider: CloudProvider) -> Bool { hasConsent(provider) && isConfigured(provider) }
    /// Saves the key and the person's OK in one step, so a failure leaves neither. A blank key is right only for a server that takes none.
    func connect(_ provider: CloudProvider, key: String) throws {
        try provider.connect(key: key) { try setConsent(provider, granted: $0) }
        if !key.allSatisfy(\.isWhitespace) { keyedProviders.insert(provider); keyChanges += 1 }
        Task { await prefetchModels() }
    }
    func disconnect(_ provider: CloudProvider) throws {
        if selectedModel?.provider == provider { try setModel(nil) }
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
        var seen: Int, found: Set<CloudProvider>
        repeat {
            seen = keyChanges
            found = await Task.detached(priority: .utility) { Self.readKeyedProviders() }.value
        } while keyChanges != seen
        guard found != keyedProviders else { return }
        keyedProviders = found
    }
    /// Returns once the Keychain read `load` started has landed, so a turn never sees a key as missing for want of it.
    func keysReady() async { await keyRead?.value }
    /// The models an `imageOutput` value can draw with, or its built-in names when the provider's list cannot be read.
    func imageModels(for output: String, refresh: Bool = false) async -> [String] {
        guard let provider = ImageProvider(rawValue: output) else { return [] }
        return await ImageModelList.shared.models(for: provider, consent: consent, refresh: refresh)
    }

    /// The model for one turn: the one the person selected, or `choice`, a `--model` from the command line, for this turn alone. Consent and keys still apply, and a model that cannot start fails the turn with why.
    /// Cloud models get the larger reply budget they can use; the request is returned with it. `machinePaced` is a turn no one waits on between rounds; `quickReasoning` is a spoken turn, which thinks as little as the model allows.
    /// `notices` are quiet lines shown above the reply.
    func routed(_ request: ModelRequest, local: DeferredBackend, choice: ModelArgument? = nil, machinePaced: Bool = false, quickReasoning: Bool = false, notices: [String] = [], adapt: @escaping @Sendable (Int, ModelRequest) -> ModelRequest = { $1 },
                build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, request: ModelRequest) {
        await keysReady()
        var router = self.router(choice: choice)
        router.machinePaced = machinePaced
        router.quickReasoning = quickReasoning
        let model = await RoutedChatModel.make(router: router, local: local, notices: notices, adapt: adapt, build: build)
        var request = request
        if router.selection?.leavesMac == true { request.maxTokens = ModelRouter.cloudReplyTokens }
        return (model, request)
    }

    /// The selected model as a backend for a side job (spotting, memory suggestions, summaries), or nil when none is selected or it cannot start: the job is off then.
    func sideBackend() async -> LocalBackend? {
        await keysReady()
        return await router().sideBackend(local: deferredModel().backend)
    }

    /// What background learning may spend now: the unattended limit per day, the shared day count, and the network.
    func sideAllowance() -> SideAllowance {
        SideAllowance(background: backgroundUsage, backgroundLimit: settingsFile.value.unattendedUsageLimit, day: usage, dayLimit: settingsFile.value.dailyUsageLimit, online: ModelRouter.isOnline)
    }

    /// Where the desktop worker, its checker and the screen reader run, and where a side job such as the skill review runs: the selected model and no other.
    /// `backend` refuses with the reason when that model cannot start; `remote` is nil then, so a side job simply does not run.
    /// `window` is the selected model's context window, which sizes what the worker reads (screenshots, results); nil falls back to this Mac's.
    func subAgents(local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument?, window: Int? = nil, need: @escaping @Sendable () -> ModelRouter.Need) -> (backend: DeferredBackend, remote: @Sendable () async -> LocalBackend?) {
        let router = router(choice: choice)
        return (DeferredBackend(contextSize: window ?? local.contextSize) { await router.workerBackend(local: local) }, { await router.sideBackend(local: local) })
    }

    /// The router for the selected model, or for `choice`.
    func router(choice: ModelArgument? = nil) -> ModelRouter {
        let keyed = keyedProviders
        var chosen = selectedModel
        if let choice { chosen = selection(of: choice) }
        var router = ModelRouter(selection: chosen, consent: consent, baseURLs: settingsFile.value.cloudBaseURLs, hasKey: { keyed.contains($0) })
        router.efforts = settingsFile.value.reasoningEffort
        router.online = { [online] in online }
        return router
    }

    /// A provider named without a model uses the selected model's id when that is the same provider, else it names no model.
    private func selection(of choice: ModelArgument) -> SelectedModel? {
        switch choice.route {
        case "apple": return .apple
        case "pcc": return .pcc
        default:
            guard let provider = CloudProvider(rawValue: choice.route) else { return nil }
            if let id = choice.model { return .cloud(provider, id: id) }
            if case .cloud(provider, let id)? = selectedModel { return .cloud(provider, id: id) }
            return nil
        }
    }

    /// The context window of the selected model before the request exists, so what is sized to the window (memory) follows the model that will answer, not this Mac's.
    func primaryWindow(local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil) async -> Int {
        await keysReady()
        return await router(choice: choice).firstWindow(local: local, localSeesImages: localSeesImages)
    }

    /// One short round on the selected model, to learn before the person's first message whether it answers.
    func testModel() async {
        guard let tested = selectedModel else { return }
        modelCheck = .testing
        let failure = await Self.probe(routed(ModelRequest(system: "Reply with OK.", messages: [.user("Hi")], maxTokens: 16), local: deferredModel().backend) { FoundationChatModel(backend: $0) })
        guard selectedModel == tested else { return }
        modelCheck = failure.map(ModelCheck.failed) ?? .passed
        if failure == nil { await prefetchModels() }
    }

    private static func probe(_ route: (model: RoutedChatModel, request: ModelRequest)) async -> ModelFailure? {
        defer { Task { await route.model.finished() } }
        do { for try await _ in route.model.stream(route.request) {} }
        catch { return ModelFailure.reported(matching: error.localizedDescription) ?? ModelFailure(.unknown, error.localizedDescription, actions: [.retry]) }
        return nil
    }

    func setVoice(enabled: Bool, key: PushToTalkKey) throws {
        try settingsFile.update { $0.voiceEnabled = enabled; $0.voiceKey = key.rawValue }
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
    /// Tells the sources service only about what it acts on changing.
    private func reachServices(_ latest: RickSettings) {
        let next = ServiceSettings(latest)
        let before = servicesSeen
        servicesSeen = next
        onAttentionChange?()
        if next.sources != before.sources { onSourcesChange?() }
    }
    func setProactive(_ change: (inout ProactiveSettings) -> Void) throws {
        try settingsFile.update { change(&$0.proactive) }
        onAttentionChange?()
        proactive.tick()
    }
    func setAppControl(_ on: Bool) throws { try settingsFile.update { $0.appControl = on } }
    func setCancelWindow(_ on: Bool) throws { try settingsFile.update { $0.cancelWindow = on } }
    func setFrontContext(_ on: Bool) throws { try settingsFile.update { $0.frontContext = on } }
    func forgetPermission(_ key: String) throws { try settingsFile.update { $0.alwaysAllow.removeAll { $0 == key } } }
    func forgetAllPermissions() throws { try settingsFile.update { $0.alwaysAllow = [] } }
    func setSearchInsideFiles(_ enabled: Bool) throws { try settingsFile.update { $0.searchInsideFiles = enabled }; FileSearch.apply(settingsFile.value) }
    func setBrowserEngine(_ engine: BrowserEngine) throws { try settingsFile.update { $0.browserEngine = engine } }

    /// Brings up the window that shows Rick's browser, where the person can watch and take over.
    func showBrowser(from request: String? = nil) { if let webKit = toolSystem.webKit { BrowserWindow.shared.show(webKit, from: request) } }
    /// Rick's browser for the chat's browser card and the iPhone's view of it.
    var browser: (any BrowserPreviewing)? { toolSystem.webKit }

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
        var store = AttachmentStore(directory: home.attachments)
        store.onRemoved = { [weak self] files in Task { @MainActor in await self?.phone?.removeFromICloud(files) } }
        Task.detached(priority: .utility) { [database, store] in
            do { try await store.removeOrphans(from: database) } catch { RickLog.error("Could not remove unused attachments: \(error.localizedDescription)") }
        }
    }
    /// How often the upkeep runs: hourly, so a Mac that slept through a day catches up within the hour.
    static let upkeepEvery = Duration.seconds(3_600)
    /// From launch on: tasks stuck waiting on an answer expire, and a backup is made once the newest copy is a day old. O(open tasks + backups) a pass, plus the copy when one is due.
    func keepUp() {
        guard upkeep == nil else { return }
        upkeep = Task(priority: .utility) { [weak self] in
            while let self, !Task.isCancelled {
                do { _ = try await self.taskStore.expireStale() } catch { RickLog.error("Could not expire stuck tasks: \(error.localizedDescription)") }
                if Backup.isDue(self.home) {
                    do { try await self.backUp(Backup.daily) } catch { RickLog.error("The daily backup failed: \(error.localizedDescription)") }
                }
                // Messages from the iPhone arrive by sync with no turn ending here, so the learner also looks hourly; that keeps the published mark fresh for the iPhone's 24-hour rule.
                await self.memoryPass?.reflect()
                try? await Task.sleep(for: Self.upkeepEvery)
            }
        }
        onQuiesce { [weak self] in self?.upkeep?.cancel() }
    }
    func readBackups() { backups = Backup.list(home) }
    /// Copies the data into ~/.rick/backups off the main actor, the live database through SQLite's online backup. A call while one runs does nothing.
    func backUp(_ reason: String = Backup.manual) async throws {
        guard !backingUp else { return }
        backingUp = true
        defer { backingUp = false; readBackups() }
        let (home, database) = (home, database)
        _ = try await Task.detached(priority: .utility) { try Backup.make(home, reason: reason) { try database.copy(to: $0) } }.value
    }
    /// Marks `entry` to be put back and restarts Rick. The next launch backs up what is there now, then restores, before the database opens.
    func restore(_ entry: Backup.Entry) throws {
        try Backup.requestRestore(home, name: entry.name)
        guard AppRestart.afterExit() else { throw ChatError.unavailable(String(localized: "Quit Rick and open it again to finish restoring the backup.")) }
        AppDelegate.requestQuit()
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
        let migrated = try MCPSecrets.migrate(imported)
        try await saveMCPs { $0 += migrated }
    }
    /// Plaintext credentials go to the Keychain before the file is written, so mcp.json only ever holds `keychain:NAME` for them.
    func addMCP(_ server: MCPServerConfig) async throws {
        try server.validate()
        guard !mcpServers.contains(where: { $0.name == server.name }) else { throw ChatError.invalidRequest("A server named \(server.name) already exists. Remove it first.") }
        let migrated = try MCPSecrets.migrate([server])
        try await saveMCPs { $0 += migrated }
    }
    /// Saves the connector's secrets, adds it (swapping out the server of the same name when `replacing`), then tests it, which starts sign-in for OAuth servers.
    func installConnector(_ connector: MCPConnector, inputs: [String: String], replacing: Bool) async throws {
        let built = try connector.server(inputs: inputs)
        guard replacing || !mcpServers.contains(where: { $0.name == connector.id }) else { throw ChatError.invalidRequest("A server named \(connector.id) already exists. Remove it first.") }
        for (name, value) in built.secrets { try MCPSecrets.set(value, named: name) }
        if replacing { try await removeMCP(connector.id) }
        try await addMCP(built.server)
        await testMCP(connector.id)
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
    func setMCPIgnoresHints(_ name: String, _ ignores: Bool) async throws {
        try await saveMCPs { servers in
            for index in servers.indices where servers[index].name == name { servers[index].ignoresHints = ignores }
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
        catch { mcpStatus[name] = error is MCPSignInNeeded ? .needsSignIn : .failed(error.localizedDescription) }
        await refreshDependencyStatus()
    }
}

/// What a turn asks of its model before it builds the prompt. They hold no main-actor state, so a turn runs them off the main actor.
extension ModelRouter {
    func firstWindow(local: DeferredBackend, localSeesImages: Bool) async -> Int {
        await capabilities(local: local.contextSize, localSeesImages: localSeesImages)?.window ?? local.contextSize
    }

    /// Reads the selected provider's model list, so `firstWindow` finds it remembered instead of waiting on the network after the prompt is built.
    func warm(local: DeferredBackend) async { await prefetchModels() }
}
