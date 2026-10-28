import Foundation
import Observation
import RChat
import RHome
import RStore

@MainActor @Observable
final class RickCore {
    let database: RickDatabase
    let home: RickHome
    let settingsFile: ConfigFile<RickSettings>
    let mcpFile: ConfigFile<[MCPServerConfig]>
    let skillLibrary: SkillLibrary
    let mcp = MCPRegistry()
    private(set) var skillCatalog: [RickSkill] = [.computer]
    private(set) var mcpStatus: [String: String] = [:]
    var extensionError: String?
    private(set) var modelStatus = AppleFoundationModel.status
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

    init(database: RickDatabase, home: RickHome) {
        self.database = database
        self.home = home
        settingsFile = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        mcpFile = ConfigFile(url: home.mcp, fallback: [], decode: MCPServerConfig.decodeFile, encode: MCPServerConfig.fileData)
        skillLibrary = SkillLibrary(directory: home.skills)
        settingsFile.onChange = { [unowned self] settings in onSessionGapChange?(settings.sessionGapMinutes) }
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
        modelStatus = AppleFoundationModel.status
        contextSize = modelStatus.isAvailable ? AppleFoundationModel.contextSize : nil
        modelName = modelStatus.isAvailable ? AppleFoundationModel.modelName : "Apple on-device model"
        supportsImages = modelStatus.isAvailable && AppleFoundationModel.supportsImages
    }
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
