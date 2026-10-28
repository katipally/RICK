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
    let models: ModelLibrary
    let runtime: ModelRuntime
    let mcp = MCPRegistry()
    private(set) var skillCatalog: [RickSkill] = [.computer]
    private(set) var mcpStatus: [String: String] = [:]
    var extensionError: String?
    private(set) var modelStatus = AppleSystemModel.status
    private(set) var modelChoice: ModelChoice
    private(set) var loadedModelID: String?
    private var dismissedBanner: String?
    private(set) var modelName = "Apple on-device model"
    private(set) var supportsImages = false
    private(set) var contextSize: Int?
    var sessionGapMinutes: Int { settingsFile.value.sessionGapMinutes }
    var maxReplyTokens: Int { min(max(settingsFile.value.localReplyTokens, 128), 2048) }
    var customInstructions: String { settingsFile.value.customInstructions }
    var computerUseEnabled: Bool { settingsFile.value.computerUseEnabled }
    var visualComputerUseEnabled: Bool { settingsFile.value.visualComputerUseEnabled }
    var disabledSkills: [String] { settingsFile.value.disabledSkills }
    var mcpServers: [MCPServerConfig] { mcpFile.value }
    var configError: String? { settingsFile.error ?? mcpFile.error }
    var onSessionGapChange: ((Int) -> Void)?
    var selectedModel: ModelSpec { ModelCatalog.requested(model: settingsFile.value.model, deepMode: settingsFile.value.deepMode) }
    var canChat: Bool { modelStatus.isAvailable || !models.ready.isEmpty }

    init(database: RickDatabase, home: RickHome) {
        self.database = database
        self.home = home
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        settingsFile = settings
        approver = Approver(settings: settings, presenter: approvals)
        toolSystem = .live(rickHome: home)
        mcpFile = ConfigFile(url: home.mcp, fallback: [], decode: MCPServerConfig.decodeFile, encode: MCPServerConfig.fileData)
        skillLibrary = SkillLibrary(directory: home.skills)
        models = ModelLibrary(folders: ModelFolders(root: home.models))
        runtime = ModelRuntime(folders: models.folders)
        modelChoice = ModelSelection.choose(requested: ModelCatalog.standard, isDownloaded: models.folders.isDownloaded, availableMemory: SystemMemory.availableBytes())
        settingsFile.onChange = { [unowned self] settings in
            onSessionGapChange?(settings.sessionGapMinutes)
            modelSelectionChanged()
        }
        models.onChange = { [unowned self] in modelSelectionChanged() }
        mcpFile.onChange = { [unowned self] _ in Task { await mcp.configure(mcpServers) } }
    }
    func load() async throws {
        settingsFile.start()
        mcpFile.start()
        await mcp.configure(mcpServers)
        await refreshSkills()
        onSessionGapChange?(sessionGapMinutes)
        refreshModelStatus()
    }
    func refreshModelStatus() {
        modelStatus = AppleSystemModel.status
        contextSize = modelStatus.isAvailable ? AppleSystemModel.contextSize : nil
        modelName = modelStatus.isAvailable ? AppleSystemModel.modelName : "Apple on-device model"
        supportsImages = modelStatus.isAvailable && AppleSystemModel.supportsImages
        Task {
            modelChoice = await runtime.choice(for: selectedModel)
            loadedModelID = await runtime.loadedModelID
        }
    }

    private func modelSelectionChanged() {
        dismissedBanner = nil
        Task { await runtime.clearFailures(); refreshModelStatus() }
    }
    func setModel(_ id: String) async throws { try settingsFile.update { $0.model = id }; modelSelectionChanged() }
    func setDeepMode(_ enabled: Bool) async throws { try settingsFile.update { $0.deepMode = enabled }; modelSelectionChanged() }

    /// Loads the selected model, or the best fallback, for one reply. Pair with `finishModel()`.
    func activateModel() async -> ModelRuntime.Activation {
        let settings = settingsFile.value
        let activation = await runtime.activate(requested: selectedModel, contextTokens: settings.contextTokens, idleMinutes: settings.modelIdleMinutes)
        modelChoice = activation.choice
        loadedModelID = await runtime.loadedModelID
        return activation
    }
    func finishModel() async { await runtime.finish() }

    /// Warms the selected model when the panel opens. Loads only what is already on disk.
    func prewarmModel() {
        let settings = settingsFile.value
        guard !models.ready.isEmpty else { return }
        Task {
            await runtime.prewarm(requested: selectedModel, contextTokens: settings.contextTokens, idleMinutes: settings.modelIdleMinutes)
            refreshModelStatus()
        }
    }

    func deleteModel(_ spec: ModelSpec) async throws {
        await runtime.unload(spec)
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

    enum BannerAction {
        case download(ModelSpec), cancel(ModelSpec)
        var title: String { if case .cancel = self { "Cancel" } else { "Download" } }
    }
    /// Shown above the composer while the selected model is not the one answering.
    var modelBanner: (text: String, action: BannerAction?)? {
        guard let offered = modelChoice.offeredDownload else { return modelChoice.banner.flatMap { $0 == dismissedBanner ? nil : ($0, nil) } }
        if case .downloading(let fraction) = status(of: offered) {
            return ("Downloading \(offered.displayName), \(fraction.formatted(.percent.precision(.fractionLength(0)))). Using \(modelChoice.spec.displayName) until it finishes.", .cancel(offered))
        }
        if let failure = models.failures[offered.id] { return (failure, .download(offered)) }
        return modelChoice.banner.flatMap { $0 == dismissedBanner ? nil : ($0, .download(offered)) }
    }
    func perform(_ action: BannerAction) {
        switch action {
        case .download(let spec): models.download(spec)
        case .cancel(let spec): models.cancel(spec)
        }
    }
    func dismissBanner() { dismissedBanner = modelChoice.banner }
    func setSessionGap(_ minutes: Int) async throws {
        try settingsFile.update { $0.sessionGapMinutes = minutes }
        onSessionGapChange?(minutes)
    }
    func setReplyTokens(_ tokens: Int) async throws { try settingsFile.update { $0.localReplyTokens = min(max(tokens, 128), 2048) } }
    func setInstructions(_ text: String) async throws { try settingsFile.update { $0.customInstructions = text } }
    func setComputerUseEnabled(_ enabled: Bool) async throws { try settingsFile.update { $0.computerUseEnabled = enabled } }
    func setVisualComputerUseEnabled(_ enabled: Bool) async throws { try settingsFile.update { $0.visualComputerUseEnabled = enabled } }
    var enabledSkills: [RickSkill] {
        skillCatalog.filter { !disabledSkills.contains($0.name) && ($0.name != RickSkill.computer.name || computerUseEnabled) }
    }
    func refreshSkills() async {
        do {
            skillCatalog = [.computer] + (try await skillLibrary.list())
            let issues = try await skillLibrary.issues()
            extensionError = issues.isEmpty ? nil : issues.prefix(5).joined(separator: "\n")
        }
        catch { extensionError = error.localizedDescription }
    }
    func importSkill(_ url: URL) async throws { _ = try await skillLibrary.install(from: url); await refreshSkills() }
    func removeSkill(_ name: String) async throws {
        try await skillLibrary.remove(name: name)
        try settingsFile.update { $0.disabledSkills.removeAll { $0 == name } }
        await refreshSkills()
    }
    func setSkillEnabled(_ name: String, _ enabled: Bool) async throws {
        if name == RickSkill.computer.name { try await setComputerUseEnabled(enabled); return }
        try settingsFile.update { $0.disabledSkills = $0.disabledSkills.filter { $0 != name } + (enabled ? [] : [name]) }
    }
    func addMCPs(_ json: String) async throws {
        let imported = try MCPServerConfig.importJSON(json)
        guard imported.allSatisfy({ server in !mcpServers.contains(where: { $0.name == server.name }) }) else {
            throw ChatError.invalidRequest("A server with this name already exists. Remove it before adding a replacement.")
        }
        try await saveMCPs(mcpServers + imported)
    }
    func setMCPEnabled(_ name: String, _ enabled: Bool) async throws {
        let next = mcpServers.map { server in var server = server; if server.name == name { server.enabled = enabled }; return server }
        try await saveMCPs(next)
    }
    func removeMCP(_ name: String) async throws { try await saveMCPs(mcpServers.filter { $0.name != name }); mcpStatus.removeValue(forKey: name) }
    private func saveMCPs(_ next: [MCPServerConfig]) async throws {
        try mcpFile.update { $0 = next }
        await mcp.configure(next)
    }
    func testMCP(_ name: String) async {
        mcpStatus[name] = "Connecting…"
        await mcp.disconnect(name)
        do { mcpStatus[name] = "Connected · \(try await mcp.tools(server: name).count) tools" }
        catch { mcpStatus[name] = error.localizedDescription }
    }
}
