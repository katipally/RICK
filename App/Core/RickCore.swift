import Foundation
import Observation
import RChat
import RStore

@MainActor @Observable
final class RickCore {
    let database: RickDatabase
    let settings: SettingsStore
    let skillLibrary: SkillLibrary
    let mcp = MCPRegistry()
    private(set) var skillCatalog: [RickSkill] = [.computer]
    private(set) var disabledSkills: [String] = []
    private(set) var mcpServers: [MCPServerConfig] = []
    private(set) var mcpStatus: [String: String] = [:]
    var extensionError: String?
    private(set) var modelStatus = AppleFoundationModel.status
    private(set) var modelName = "Apple on-device model"
    private(set) var supportsImages = false
    private(set) var contextSize: Int?
    private(set) var sessionGapMinutes = 30
    private(set) var maxReplyTokens = 512
    private(set) var customInstructions = ""
    private(set) var computerUseEnabled = false
    private(set) var visualComputerUseEnabled = false
    var onSessionGapChange: ((Int) -> Void)?

    init(database: RickDatabase) {
        self.database = database
        settings = SettingsStore(db: database)
        skillLibrary = SkillLibrary(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rick/Skills", isDirectory: true))
    }
    func load() async throws {
        sessionGapMinutes = try await settings.get("session_gap_minutes", as: Int.self) ?? 30
        let storedTokens = try await settings.get("local_reply_tokens", as: Int.self) ?? 512
        maxReplyTokens = min(max(storedTokens, 128), 2048)
        customInstructions = try await settings.get("custom_instructions", as: String.self) ?? ""
        computerUseEnabled = try await settings.get("computer_use_enabled", as: Bool.self) ?? false
        visualComputerUseEnabled = try await settings.get("visual_computer_use_enabled", as: Bool.self) ?? false
        disabledSkills = try await settings.get("disabled_skills", as: [String].self) ?? []
        mcpServers = try await settings.get("mcp_servers", as: [MCPServerConfig].self) ?? []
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
        try await settings.set("session_gap_minutes", to: minutes)
        sessionGapMinutes = minutes
        onSessionGapChange?(minutes)
    }
    func setReplyTokens(_ tokens: Int) async throws {
        let value = min(max(tokens, 128), 2048)
        try await settings.set("local_reply_tokens", to: value)
        maxReplyTokens = value
    }
    func setInstructions(_ text: String) async throws {
        try await settings.set("custom_instructions", to: text)
        customInstructions = text
    }
    func setComputerUseEnabled(_ enabled: Bool) async throws {
        try await settings.set("computer_use_enabled", to: enabled)
        computerUseEnabled = enabled
    }
    func setVisualComputerUseEnabled(_ enabled: Bool) async throws {
        try await settings.set("visual_computer_use_enabled", to: enabled)
        visualComputerUseEnabled = enabled
    }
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
        let next = disabledSkills.filter { $0 != name }
        try await settings.set("disabled_skills", to: next); disabledSkills = next
        await refreshSkills()
    }
    func setSkillEnabled(_ name: String, _ enabled: Bool) async throws {
        if name == RickSkill.computer.name { try await setComputerUseEnabled(enabled); return }
        let next = disabledSkills.filter { $0 != name } + (enabled ? [] : [name])
        try await settings.set("disabled_skills", to: next); disabledSkills = next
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
        try await settings.set("mcp_servers", to: next)
        mcpServers = next; await mcp.configure(next)
    }
    func testMCP(_ name: String) async {
        mcpStatus[name] = "Connecting…"
        await mcp.disconnect(name)
        do { mcpStatus[name] = "Connected · \(try await mcp.tools(server: name).count) tools" }
        catch { mcpStatus[name] = error.localizedDescription }
    }
}
