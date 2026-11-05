import Foundation
import Observation
import RChat
import RComputer
import REngine
import RHome
import RMCP
import RModels
import RStore
import RTools
import os

@MainActor @Observable
final class RickCore {
    let database: RickDatabase
    let home: RickHome
    let settingsFile: ConfigFile<RickSettings>
    let mcpFile: ConfigFile<[MCPServerConfig]>
    let skillLibrary: SkillLibrary
    let approver: Approver
    let approvals = InlineApprovalPresenter()
    let toolSystem: ToolSystem
    let cardSources: CardSources
    let mcp = MCPRegistry()
    let taskJournal: AgentTaskJournal
    let taskStore: TaskStore
    let waitStore: WaitStore
    /// Set by the engine once it exists. Chat turns read it when they start, so a turn before then simply has no `start_task`.
    var delegate: (any TaskDelegating)? { didSet { backgroundTasks.delegate = delegate } }
    let backgroundTasks: BackgroundTasks
    /// The memory block each turn read, until the chat takes it to show which memories shaped the reply.
    let turnMemory = TurnMemoryLog()
    /// The app the person used before Rick, for a turn about the desktop. A test replaces it, since the front app of the machine running it is no part of what a turn builds.
    @ObservationIgnored var screenHint: @MainActor () -> String = { ScreenContextMonitor.shared.targetHint }
    /// Set once the app has built it, so the approval card can show the spoken exchange.
    var voiceApprovals: VoiceApprovals?
    /// Set once the app has built it, so Settings can say what the wake word and speaking over Rick are doing.
    var ambient: AmbientListener?
    let audit: AuditStore
    let voiceModel: NeuralVoiceModel
    private(set) var skillCatalog: [RickSkill] = []
    /// Runs a turn for every surface, so a conversation continued from the Notch or the command line sees the other's messages.
    @ObservationIgnored private(set) lazy var runner = TurnRunner(store: taskStore, waits: waitStore) { [unowned self] job in try await self.prepareTurn(job) }
    @ObservationIgnored private(set) lazy var skillReviewer = SkillReviewer(library: skillLibrary) { [unowned self] in await refreshSkills() }
    private(set) var mcpStatus: [String: MCPTestStatus] = [:]
    private(set) var dependencyStatus: [String: MCPDependencyStatus] = [:]
    var extensionError: String?
    let consent = ConsentLedger()
    let routeHealth = RouteHealth()
    let probes = CapabilityProbes()
    /// Providers that have a key in the Keychain, for Settings. The key itself is never held here.
    private(set) var keyedProviders: Set<CloudProvider> = []
    private(set) var modelStatus = AppleSystemModel.status
    private var sessionWarmTask: Task<Void, Never>?
    @ObservationIgnored private var networkWatch: Task<Void, Never>?
    private(set) var modelName = "Apple on-device model"
    private(set) var supportsImages = false
    private(set) var contextSize: Int?
    var sessionGapMinutes: Int { settingsFile.value.sessionGapMinutes }
    var maxReplyTokens: Int { min(max(settingsFile.value.localReplyTokens, 128), 2048) }
    var customInstructions: String { settingsFile.value.customInstructions }
    var disabledSkills: [String] { settingsFile.value.disabledSkills }
    var mcpServers: [MCPServerConfig] { mcpFile.value }
    var configError: String? { settingsFile.error ?? mcpFile.error }
    var onSessionGapChange: ((Int) -> Void)?
    /// Work that has to finish before the data folder is erased, registered by whatever else writes into it: the engine, the chat.
    @ObservationIgnored private(set) var quiescers: [@MainActor () async -> Void] = []
    func onQuiesce(_ work: @escaping @MainActor () async -> Void) { quiescers.append(work) }
    var onVoiceChange: (() -> Void)?
    var voiceEnabled: Bool { settingsFile.value.voiceEnabled }
    var naturalVoiceEnabled: Bool { settingsFile.value.naturalVoice }
    var autoOpenOnAnswer: Bool { settingsFile.value.autoOpenOnAnswer }
    var notifyTaskUpdates: Bool { settingsFile.value.notifyTaskUpdates }
    var voiceKey: PushToTalkKey { PushToTalkKey(rawValue: settingsFile.value.voiceKey) ?? .option }
    var canChat: Bool { modelStatus.isAvailable }
    var onboardingCompleted: Bool { settingsFile.value.onboardingCompleted }

    init(database: RickDatabase, home: RickHome) {
        self.database = database
        self.home = home
        voiceModel = NeuralVoiceModel(folder: home.models.appendingPathComponent("phonon", isDirectory: true))
        let tasks = TaskStore(database: database)
        taskStore = tasks
        waitStore = WaitStore(database: database)
        backgroundTasks = BackgroundTasks(store: tasks)
        taskJournal = AgentTaskJournal(store: tasks)
        audit = AuditStore(database: database)
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        settingsFile = settings
        approver = Approver(settings: settings, presenter: approvals, audit: audit, tasks: tasks)
        let system = ToolSystem.live(rickHome: home, searchInsideFiles: { await MainActor.run { settings.value.searchInsideFiles } }, shellSandbox: { await MainActor.run { settings.value.shellSandbox } }, useRealProfile: { await MainActor.run { settings.value.browserUseRealProfile } },
                            allowedBrowsers: { await MainActor.run { settings.value.browserConsent.map(Set.init) } },
                            agreeToDownload: { [approver] card in try await approver.authorize(ApprovalRequest(tool: "browse", action: "download", summary: card, risk: .system, caller: "browser")) })
        toolSystem = system
        cardSources = CardSources(system, tasks: tasks)
        mcpFile = ConfigFile(url: home.mcp, fallback: [], decode: MCPServerConfig.decodeFile, encode: MCPServerConfig.fileData)
        skillLibrary = SkillLibrary(directory: home.skills, builtins: DesktopWorkflows.skills)
        consent.replace(with: settings.value.cloudConsent)
        settingsFile.onChange = { [unowned self] settings in
            consent.replace(with: settings.cloudConsent)
            FileSearch.apply(settings)
            onSessionGapChange?(settings.sessionGapMinutes)
            onVoiceChange?()
            if !settings.browserUseRealProfile { Task { do { try await toolSystem.browser?.revokeRealProfile() } catch { RickLog.error("Browser login copy: \(error.localizedDescription)") } } }
            keepParkedSession(settings)
            applyRetention(settings)
        }
        mcpFile.onChange = { [unowned self] _ in Task { await mcp.configure(mcpServers); await refreshDependencyStatus() } }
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
        keepParkedSession(settingsFile.value)
        keyedProviders = Set(CloudProvider.allCases.filter { (try? CloudProvider.keychain.read($0.rawValue)) != nil })
        mcpFile.start()
        await mcp.configure(mcpServers)
        Task { _ = await probes.refresh() }
        await refreshSkills()
        onSessionGapChange?(sessionGapMinutes)
        refreshModelStatus()
    }
    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "perf")
    func refreshModelStatus() {
        let interval = Self.signposter.beginInterval("refreshModelStatus")
        defer { Self.signposter.endInterval("refreshModelStatus", interval) }
        let status = AppleSystemModel.status
        // Reading the context size and name takes about 13 ms each on the main actor, and they change only with availability.
        if status != modelStatus || status.isAvailable && contextSize == nil {
            contextSize = status.isAvailable ? AppleSystemModel.contextSize : nil
            modelName = status.isAvailable ? AppleSystemModel.modelName : "Apple on-device model"
            supportsImages = status.isAvailable && AppleSystemModel.supportsImages
        }
        if status != modelStatus { modelStatus = status }
    }

    private func keepParkedSession(_ settings: RickSettings) {
        FoundationChatModel.keepParkedSession(for: .seconds(min(max(settings.modelIdleMinutes, 1), 10_080) * 60))
    }

    /// What a reply on this Mac would use: Apple's on-device model, whose window is known without loading anything.
    /// `backend.wasUsed` tells whether a turn ended up on it.
    func deferredModel() -> (backend: DeferredBackend, seesImages: Bool) {
        (DeferredBackend(.apple), supportsImages)
    }

    /// Warms Apple's on-device session when the panel opens, with the instructions and tools the next message will most likely get.
    /// A route that starts elsewhere and a turn already running are left alone. One warm-up at a time.
    func prewarmSession() {
        guard canChat, sessionWarmTask == nil, !FoundationChatModel.isRunning, !FoundationChatModel.isUnderMemoryPressure else { return }
        sessionWarmTask = Task {
            defer { sessionWarmTask = nil }
            let local = deferredModel()
            let kit = await turnKit(source: .notch, local: local.backend, localSeesImages: local.seesImages, messages: [], turnContext: "", userWords: "", taskID: nil, stop: {})
            guard !Task.isCancelled, startsOnDevice(kit.request, local: local.backend, localSeesImages: local.seesImages) else { return }
            let fit = kit.fits.fit(window: local.backend.contextSize)
            FoundationChatModel.prewarm(backend: .apple, system: fit.system, tools: RecoveringTools.wrap(fit.tools))
        }
    }

    var routePreference: RoutePreference { RoutePreference(setting: settingsFile.value.route) }
    func setRoute(_ preference: RoutePreference) throws {
        try settingsFile.update { $0.route = preference.setting }
        Task { await prefetchModels() }
    }
    func cloudModel(for provider: CloudProvider) -> String { settingsFile.value.cloudModels[provider.rawValue] ?? provider.defaultModel }
    func setCloudModel(_ id: String, for provider: CloudProvider) throws { try settingsFile.update { $0.cloudModels[provider.rawValue] = id } }
    var fallbackToLocal: Bool { settingsFile.value.fallbackToLocal }
    func setFallbackToLocal(_ on: Bool) throws { try settingsFile.update { $0.fallbackToLocal = on } }
    /// The thinking level for a provider's `rawValue`, or `local`.
    func reasoningEffort(for key: String) -> Effort { settingsFile.value.reasoningEffort[key].flatMap(Effort.init(rawValue:)) ?? .default }
    func setReasoningEffort(_ effort: Effort, for key: String) throws { try settingsFile.update { $0.reasoningEffort[key] = effort == .default ? nil : effort.rawValue } }
    /// `same`, `apple`, or a cloud provider's `rawValue`.
    var imageRoute: String { settingsFile.value.imageRoute }
    func setImageRoute(_ route: String) throws { try settingsFile.update { $0.imageRoute = route } }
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
        if !key.allSatisfy(\.isWhitespace) { keyedProviders.insert(provider) }
        routeHealth.reset(.cloud(provider))
        Task { await prefetchModels() }
    }
    func disconnect(_ provider: CloudProvider) throws {
        try provider.disconnect { try setConsent(provider, granted: $0) }
        keyedProviders.remove(provider)
    }
    /// The models an `imageOutput` value can draw with, or its built-in names when the provider's list cannot be read.
    func imageModels(for output: String, refresh: Bool = false) async -> [String] {
        guard let provider = ImageProvider(rawValue: output) else { return [] }
        return await ImageModelList.shared.models(for: provider, consent: consent, refresh: refresh)
    }

    /// The model for one turn: the first target the route allows, with the rest as honest fallbacks. Cloud targets get the larger reply
    /// budget a cloud model can use; the request is returned with it.
    /// `choice` is a `--model` from the command line: it replaces the Settings route for this turn and can name a provider's model, but consent and keys still apply.
    func routed(_ request: ModelRequest, local: LocalBackend, choice: ModelArgument? = nil, build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, request: ModelRequest) {
        await routed(request, local: DeferredBackend(local), localSeesImages: local.supportsImages, choice: choice, build: build)
    }

    func routed(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil, adapt: @escaping @Sendable (Int, ModelRequest) -> ModelRequest = { $1 },
                build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, request: ModelRequest) {
        let router = self.router(choice: choice)
        let plan = router.plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages)
        let made = await RoutedChatModel.make(plan: plan, router: router, local: local, adapt: adapt, build: build)
        var request = request
        if let first = plan.targets.first, first != .local, first != .apple { request.maxTokens = ModelRouter.cloudReplyTokens }
        return (made.model, request)
    }

    /// Where the desktop worker, its checker, the screen reader and the skill review run: on the chat's route, read at each use so a target that has gone down moves the next one along.
    /// `remote` is the first target the route allows that is not this Mac, or nil when it lands here; `backend` is that with the on-device model behind it.
    func subAgents(local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument?, need: @escaping @Sendable () -> ModelRouter.Need) -> (backend: DeferredBackend, remote: @Sendable () async -> LocalBackend?) {
        let router = router(choice: choice)
        let remote: @Sendable () async -> LocalBackend? = { await router.remoteBackend(need(), localWindow: local.contextSize, localSeesImages: localSeesImages) }
        // The desktop worker and screen reader look at screenshots, so they follow the image route even when the chat message holds none.
        let screen: @Sendable () async -> LocalBackend? = {
            var sized = need()
            sized.images = true
            return await router.remoteBackend(sized, localWindow: local.contextSize, localSeesImages: localSeesImages)
        }
        return (DeferredBackend(contextSize: local.contextSize) { if let backend = await screen() { backend } else { await local() } }, remote)
    }

    /// The backend a skill review runs on: the route's remote target, else the on-device model if this turn already used it. Nil otherwise, since a review is not worth waking a model for.
    func reviewBackend(remote: @Sendable () async -> LocalBackend?, local: DeferredBackend) async -> LocalBackend? {
        if let backend = await remote() { return backend }
        return local.wasUsed ? await local() : nil
    }

    private func router(choice: ModelArgument?) -> ModelRouter {
        var models = settingsFile.value.cloudModels
        if let choice, let id = choice.model { models[choice.route] = id }
        var router = ModelRouter(preference: choice.map { RoutePreference(setting: $0.route) } ?? routePreference, consent: consent, health: routeHealth, models: models, baseURLs: settingsFile.value.cloudBaseURLs)
        router.fallbackToLocal = settingsFile.value.fallbackToLocal
        router.efforts = settingsFile.value.reasoningEffort
        router.imageRoute = settingsFile.value.imageRoute
        return router
    }

    func startsOnDevice(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool) -> Bool {
        router(choice: nil).plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages).targets.first == .local
    }

    /// The window of every target a turn could land on, the first target first, so each gets the tools and results sized for it.
    func routeWindows(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil) async -> [Int] {
        let router = router(choice: choice)
        let plan = router.plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages)
        // Each cloud target may read its provider's model list, so they are read together and returned in the plan's order.
        return await withTaskGroup(of: (Int, Int).self) { group in
            for (index, target) in plan.targets.enumerated() { group.addTask { (index, await router.window(of: target, local: local.contextSize)) } }
            var windows = [Int](repeating: 0, count: plan.targets.count)
            for await (index, window) in group { windows[index] = window }
            return windows
        }
    }

    /// Reads the model list of the provider the route is set to, so `routeWindows` finds it remembered instead of waiting on the network after the prompt is built.
    func warmWindow(choice: ModelArgument?, local: DeferredBackend) async {
        let router = router(choice: choice)
        if case .cloud(let provider) = router.preference { _ = await router.window(of: .cloud(provider), local: local.contextSize) }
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
        try settingsFile.update { $0.voiceEnabled = enabled; $0.voiceKey = key.rawValue }
        onVoiceChange?()
    }

    func setNaturalVoice(_ enabled: Bool) throws { try settingsFile.update { $0.naturalVoice = enabled } }
    func setAutoOpenOnAnswer(_ enabled: Bool) throws { try settingsFile.update { $0.autoOpenOnAnswer = enabled } }
    func setNotifyTaskUpdates(_ enabled: Bool) throws { try settingsFile.update { $0.notifyTaskUpdates = enabled } }
    func completeOnboarding() throws { try settingsFile.update { $0.onboardingCompleted = true } }
    func setApprovalMode(_ mode: ApprovalMode) throws { try settingsFile.update { $0.approvalMode = mode } }
    func setShellSandbox(_ enabled: Bool) throws { try settingsFile.update { $0.shellSandbox = enabled } }
    func forgetPermission(_ key: String) throws { try settingsFile.update { $0.alwaysAllow.removeAll { $0 == key } } }
    func forgetAllPermissions() throws { try settingsFile.update { $0.alwaysAllow = [] } }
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

    func setSessionGap(_ minutes: Int) async throws {
        try settingsFile.update { $0.sessionGapMinutes = minutes }
        onSessionGapChange?(minutes)
    }
    func setReplyTokens(_ tokens: Int) async throws { try settingsFile.update { $0.localReplyTokens = min(max(tokens, 128), 2048) } }
    func setModelIdleMinutes(_ minutes: Int) async throws { try settingsFile.update { $0.modelIdleMinutes = min(max(minutes, 1), 10_080) } }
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
    func refreshDependencyStatus() async {
        var next: [String: MCPDependencyStatus] = [:]
        for server in Set(skillCatalog.flatMap { $0.mcp.map(\.server) }) { next[server] = await mcp.status(of: server) }
        dependencyStatus = next
    }
    func importSkill(_ url: URL) async throws { _ = try await skillLibrary.install(from: url); await refreshSkills() }
    func removeSkill(_ name: String) async throws {
        try await skillLibrary.remove(name: name)
        try settingsFile.update { $0.disabledSkills.removeAll { $0 == name } }
        await refreshSkills()
    }
    func setSkillEnabled(_ name: String, _ enabled: Bool) async throws {
        try settingsFile.update { $0.disabledSkills = $0.disabledSkills.filter { $0 != name } + (enabled ? [] : [name]) }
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
