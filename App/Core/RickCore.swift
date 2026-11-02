import Foundation
import Observation
import RChat
import RHome
import RModels
import RStore
import RTools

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
    let models: ModelLibrary
    let runtime: ModelRuntime
    let mcp = MCPRegistry()
    let taskJournal: AgentTaskJournal
    let taskStore: TaskStore
    let waitStore: WaitStore
    /// Set once the app has built it, so the approval card can show the spoken exchange.
    var voiceApprovals: VoiceApprovals?
    let audit: AuditStore
    private(set) var skillCatalog: [RickSkill] = []
    @ObservationIgnored private(set) lazy var skillReviewer = SkillReviewer(library: skillLibrary) { [unowned self] in await refreshSkills() }
    private(set) var mcpStatus: [String: String] = [:]
    private(set) var dependencyStatus: [String: MCPDependencyStatus] = [:]
    var extensionError: String?
    let consent = ConsentLedger()
    let routeHealth = RouteHealth()
    let probes = CapabilityProbes()
    /// Providers that have a key in the Keychain, for Settings. The key itself is never held here.
    private(set) var keyedProviders: Set<CloudProvider> = []
    private(set) var modelStatus = AppleSystemModel.status
    private(set) var modelChoice: ModelChoice
    private(set) var loadedModelID: String?
    private var refreshTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var sessionWarmTask: Task<Void, Never>?
    private var modelKeys = RickCore.modelKeys(of: RickSettings())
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
    var onVoiceChange: (() -> Void)?
    var voiceEnabled: Bool { settingsFile.value.voiceEnabled }
    var autoOpenOnAnswer: Bool { settingsFile.value.autoOpenOnAnswer }
    var voiceKey: PushToTalkKey { PushToTalkKey(rawValue: settingsFile.value.voiceKey) ?? .option }
    var selectedModel: ModelSpec { ModelCatalog.requested(model: settingsFile.value.model) }
    var canChat: Bool { modelStatus.isAvailable || !models.ready.isEmpty }

    init(database: RickDatabase, home: RickHome, fileIndex: FileIndex? = nil) {
        self.database = database
        self.home = home
        let tasks = TaskStore(database: database)
        taskStore = tasks
        waitStore = WaitStore(database: database)
        taskJournal = AgentTaskJournal(store: tasks)
        audit = AuditStore(database: database)
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        settingsFile = settings
        approver = Approver(settings: settings, presenter: approvals, audit: audit, tasks: tasks)
        let system = ToolSystem.live(rickHome: home, fileIndex: fileIndex, useRealProfile: { await MainActor.run { settings.value.browserUseRealProfile } },
                            allowedBrowsers: { await MainActor.run { settings.value.browserConsent.map(Set.init) } },
                            agreeToDownload: { [approver] card in try await approver.authorize(ApprovalRequest(tool: "browse", action: "download", summary: card, risk: .system, caller: "browser")) })
        toolSystem = system
        cardSources = CardSources(system, tasks: tasks)
        mcpFile = ConfigFile(url: home.mcp, fallback: [], decode: MCPServerConfig.decodeFile, encode: MCPServerConfig.fileData)
        skillLibrary = SkillLibrary(directory: home.skills, builtins: DesktopWorkflows.skills)
        models = ModelLibrary(folders: ModelFolders(root: home.models))
        let modelRuntime = ModelRuntime(folders: models.folders)
        runtime = modelRuntime
        fileIndex?.pauseEmbeddingDuringTurns(isActive: { modelRuntime.isAnswering }, waitForEnd: { await modelRuntime.waitForIdle() })
        modelChoice = ModelSelection.choose(requested: ModelCatalog.standard, isDownloaded: models.folders.isDownloaded, availableMemory: SystemMemory.availableBytes())
        consent.replace(with: settings.value.cloudConsent)
        settingsFile.onChange = { [unowned self] settings in
            consent.replace(with: settings.cloudConsent)
            onSessionGapChange?(settings.sessionGapMinutes)
            onVoiceChange?()
            if !settings.browserUseRealProfile { Task { do { try await toolSystem.browser?.revokeRealProfile() } catch { RickLog.error("Browser login copy: \(error.localizedDescription)") } } }
            if Self.modelKeys(of: settings) != modelKeys { modelSelectionChanged() }
        }
        models.onChange = { [unowned self] in modelSelectionChanged() }
        mcpFile.onChange = { [unowned self] _ in Task { await mcp.configure(mcpServers); await refreshDependencyStatus() } }
    }
    func load() async throws {
        do {
            let imported = try await taskJournal.importLegacy(from: home.data.appendingPathComponent("tasks", isDirectory: true))
            if imported > 0 { RickLog.info("Imported \(imported) saved tasks") }
        } catch { RickLog.error("Could not import saved tasks: \(error.localizedDescription)") }
        try await taskJournal.recoverInterrupted()
        do { _ = try await taskStore.enforceRetention() } catch { RickLog.error("Could not prune old tasks: \(error.localizedDescription)") }
        settingsFile.start()
        keyedProviders = Set(CloudProvider.allCases.filter { (try? CloudProvider.keychain.read($0.rawValue)) != nil })
        mcpFile.start()
        await mcp.configure(mcpServers)
        Task { _ = await probes.refresh() }
        await refreshSkills()
        onSessionGapChange?(sessionGapMinutes)
        refreshModelStatus()
    }
    func refreshModelStatus() {
        let status = AppleSystemModel.status
        // Reading the context size and name takes about 13 ms each on the main actor, and they change only with availability.
        if status != modelStatus || status.isAvailable && contextSize == nil {
            contextSize = status.isAvailable ? AppleSystemModel.contextSize : nil
            modelName = status.isAvailable ? AppleSystemModel.modelName : "Apple on-device model"
            supportsImages = status.isAvailable && AppleSystemModel.supportsImages
        }
        modelStatus = status
        refreshTask?.cancel()
        refreshTask = Task {
            let choice = await runtime.choice(for: selectedModel, contextTokens: settingsFile.value.contextTokens)
            let loadedID = await runtime.loadedModelID
            guard !Task.isCancelled else { return }
            modelChoice = choice
            loadedModelID = loadedID
        }
    }

    private static func modelKeys(of settings: RickSettings) -> (model: String, contextTokens: Int?) {
        (settings.model, settings.contextTokens)
    }

    private func modelSelectionChanged() {
        modelKeys = Self.modelKeys(of: settingsFile.value)
        Task { await runtime.clearFailures(); refreshModelStatus() }
    }
    func setModel(_ id: String) async throws { try settingsFile.update { $0.model = id }; modelSelectionChanged() }

    /// Loads the selected model, or the best fallback, for one reply. Pair with `finishModel()`.
    func activateModel() async -> ModelRuntime.Activation {
        let settings = settingsFile.value
        let activation = await runtime.activate(requested: selectedModel, contextTokens: settings.contextTokens, idleMinutes: settings.modelIdleMinutes)
        modelChoice = activation.choice
        loadedModelID = await runtime.loadedModelID
        return activation
    }
    func finishModel() async { await runtime.finish() }

    /// What a reply on this Mac would use, decided without loading it. `activation` loads it the first time a turn lands on it;
    /// pair with `finishModel(_:)`. The window and tool set follow the model asked for; a load that then fails falls back to Apple's.
    /// `notice` is told when a load starts and, once it ends, why another model answered, if one did.
    func deferredModel(notice: @escaping @MainActor @Sendable (String?) -> Void) async -> (backend: DeferredBackend, activation: LazyActivation, choice: ModelChoice, seesImages: Bool) {
        let settings = settingsFile.value
        let choice = await runtime.choice(for: selectedModel, contextTokens: settings.contextTokens)
        let window = ModelCatalog.contextTokens(for: choice.spec, override: settings.contextTokens) ?? LocalBackend.apple.contextSize
        let activation = LazyActivation { [self] in await activateModel(notice: notice) }
        let seesImages = choice.spec.isDownloadable ? choice.spec.capabilities.contains(.vision) : supportsImages
        return (DeferredBackend(contextSize: window) { await activation.get().backend }, activation, choice, seesImages)
    }
    private func activateModel(notice: @MainActor @Sendable (String?) -> Void) async -> ModelRuntime.Activation {
        let target = selectedModel
        if models.ready.contains(target.id), loadedModelID != target.id { notice("Loading \(target.displayName)…") }
        let loaded = await activateModel()
        notice(loaded.choice.banner)
        return loaded
    }
    func finishModel(_ activation: LazyActivation) async { if await activation.wasUsed() { await finishModel() } }

    /// Warms the selected model when the panel opens. Loads only what is already on disk.
    func prewarmModel() {
        let settings = settingsFile.value
        guard !models.ready.isEmpty, prewarmTask == nil, loadedModelID != selectedModel.id else { return }
        prewarmTask = Task {
            await runtime.prewarm(requested: selectedModel, contextTokens: settings.contextTokens, idleMinutes: settings.modelIdleMinutes)
            prewarmTask = nil
            refreshModelStatus()
        }
    }

    /// Warms Apple's on-device session when the panel opens, with the instructions and tools the next message will most likely get.
    /// A route that starts elsewhere, an MLX model (its prewarm ignores the prompt) and a turn already running are left alone. One warm-up at a time.
    func prewarmSession() {
        guard canChat, sessionWarmTask == nil, !FoundationChatModel.isRunning else { return }
        sessionWarmTask = Task {
            defer { sessionWarmTask = nil }
            let local = await deferredModel { _ in }
            guard !local.choice.spec.isDownloadable else { return }
            let kit = await turnKit(local: local.backend, localSeesImages: local.seesImages, messages: [], turnContext: "", userWords: "", taskID: nil, caller: "chat",
                                    notes: await memoryNote(matching: "", contextTokens: local.backend.contextSize), stop: {})
            guard !Task.isCancelled, startsOnDevice(kit.request, local: local.backend, localSeesImages: local.seesImages) else { return }
            let fit = kit.fits.fit(window: local.backend.contextSize)
            FoundationChatModel.prewarm(backend: .apple, system: fit.system, tools: RecoveringTools.wrap(fit.tools))
        }
    }

    func deleteModel(_ spec: ModelSpec) async throws {
        guard await runtime.unload(spec) else { throw ModelError.inUse(spec.displayName) }
        try await models.delete(spec)
    }

    enum ModelStatus: Equatable { case builtIn, notDownloaded, downloading(Double), ready, loaded }
    func status(of spec: ModelSpec) -> ModelStatus {
        if !spec.isDownloadable { return .builtIn }
        if let fraction = models.progress[spec.id] { return .downloading(fraction) }
        if models.isDownloading(spec) { return .downloading(0) }
        if loadedModelID == spec.id { return .loaded }
        return models.ready.contains(spec.id) ? .ready : .notDownloaded
    }

    var routePreference: RoutePreference { RoutePreference(setting: settingsFile.value.route) }
    func setRoute(_ preference: RoutePreference) throws { try settingsFile.update { $0.route = preference.setting } }
    func cloudModel(for provider: CloudProvider) -> String { settingsFile.value.cloudModels[provider.rawValue] ?? provider.defaultModel }
    func setCloudModel(_ id: String, for provider: CloudProvider) throws { try settingsFile.update { $0.cloudModels[provider.rawValue] = id } }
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
    func saveKey(_ key: String, for provider: CloudProvider) throws {
        try CloudProvider.keychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: provider.rawValue)
        keyedProviders.insert(provider)
        routeHealth.reset(.cloud(provider))
    }
    func removeKey(for provider: CloudProvider) throws {
        try CloudProvider.keychain.delete(provider.rawValue)
        keyedProviders.remove(provider)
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
        if let first = plan.targets.first, first != .local { request.maxTokens = ModelRouter.cloudReplyTokens }
        return (made.model, request)
    }

    private func router(choice: ModelArgument?) -> ModelRouter {
        var models = settingsFile.value.cloudModels
        if let choice, let id = choice.model { models[choice.route] = id }
        return ModelRouter(preference: choice.map { RoutePreference(setting: $0.route) } ?? routePreference, consent: consent, health: routeHealth, models: models)
    }

    func startsOnDevice(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool) -> Bool {
        router(choice: nil).plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages).targets.first == .local
    }

    /// The window of the target a turn would start on, so the tool list is sized for the model that reads it.
    func primaryWindow(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil) async -> Int {
        let plan = router(choice: choice).plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages)
        return await ModelRouter.window(of: plan.targets.first ?? .local, local: local.contextSize)
    }

    /// The window of every target a turn could land on, the first target first, so each gets the tools and results sized for it.
    func routeWindows(_ request: ModelRequest, local: DeferredBackend, localSeesImages: Bool, choice: ModelArgument? = nil) async -> [Int] {
        let plan = router(choice: choice).plan(.init(request), localWindow: local.contextSize, localSeesImages: localSeesImages)
        var windows: [Int] = []
        for target in plan.targets { windows.append(await ModelRouter.window(of: target, local: local.contextSize)) }
        return windows
    }

    /// What answered a turn: the routed model's current target, or the local model once it has loaded. Nil while nothing has started.
    /// After a fallback it is not what started first.
    func answer(of routed: RoutedChatModel?, local: LazyActivation) async -> (model: String, provider: String)? {
        var target = routed?.answeredBy
        if target == nil, await local.wasUsed() { target = .local }
        guard target == .local else { return routed?.recordedAnswer }
        let used = await local.get().choice.spec
        return (used.isDownloadable ? used.id : AppleSystemModel.identifier, used.isDownloadable ? "mlx-local" : "apple-local")
    }

    func setVoice(enabled: Bool, key: PushToTalkKey) throws {
        try settingsFile.update { $0.voiceEnabled = enabled; $0.voiceKey = key.rawValue }
        onVoiceChange?()
    }

    func setAutoOpenOnAnswer(_ enabled: Bool) throws { try settingsFile.update { $0.autoOpenOnAnswer = enabled } }
    func setScriptsMayAnswerApprovals(_ enabled: Bool) throws { try settingsFile.update { $0.scriptsMayAnswerApprovals = enabled } }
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
        mcpStatus[name] = "Connecting…"
        await mcp.disconnect(name)
        do { mcpStatus[name] = "Connected · \(try await mcp.tools(server: name).count) tools" }
        catch { mcpStatus[name] = error.localizedDescription }
        await refreshDependencyStatus()
    }
}
