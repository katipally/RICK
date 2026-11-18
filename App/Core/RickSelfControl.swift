import Foundation
import RApps
import RChat
import RHome
import RModels
import RTools

/// What `settings`, `models` and `connections` change, over the running app. Each write goes through the setter that Settings uses where one checks or applies more than the file write, so a change made by chat behaves like one made there.
@MainActor
struct RickSelfControl: SelfControlling {
    unowned let core: RickCore

    func settings() async -> RickSettings { core.settingsFile.value }
    func settingChanges() async -> AsyncStream<Void> { core.settingsFile.changes() }

    func apply(_ spec: SettingSpec, _ value: SettingValue) async throws {
        let next = try spec.write(value, into: core.settingsFile.value)
        switch spec.route {
        case .plain:
            try core.settingsFile.update { $0 = next }
            core.settingsFile.onChange?(core.settingsFile.value)
        case .voice:
            guard let key = PushToTalkKey(rawValue: next.voiceKey) else { throw Self.unknownKey(next.voiceKey) }
            try core.setVoice(enabled: next.voiceEnabled, key: key)
        case .dictation:
            let key = next.dictation.key
            if !key.isEmpty, PushToTalkKey(rawValue: key) == nil { throw Self.unknownKey(key) }
            try core.setDictation { $0 = next.dictation }
        case .modelChain:
            try core.setModelChain(next.modelChain.compactMap(ChainEntry.init(setting:)))
        case .cloudModels:
            let before = core.settingsFile.value.cloudModels
            try core.settingsFile.update { $0.cloudModels = next.cloudModels }
            for provider in CloudProvider.allCases where before[provider.rawValue] != next.cloudModels[provider.rawValue] { core.routeHealth.reset(.cloud(provider)) }
        }
    }

    private static func unknownKey(_ key: String) -> ChatError {
        ChatError.invalidRequest("\(key) is not a key. Use \(PushToTalkKey.allCases.map(\.rawValue).joined(separator: ", ")).")
    }

    func providers() async -> [ModelProviderInfo] {
        CloudProvider.allCases.map { ModelProviderInfo(name: $0.rawValue, configured: core.isConfigured($0), consented: core.hasConsent($0), model: core.cloudModel(for: $0)) }
    }

    nonisolated func canonical(_ field: ModelField, _ text: String) -> String? {
        switch field {
        case .chainEntry: ChainEntry(setting: text)?.setting
        case .auxSlot: AuxSlot(rawValue: text)?.rawValue
        case .auxChoice: text == "same" ? text : HelperChoice(setting: text) == .same ? nil : HelperChoice(setting: text).setting
        case .effort: Effort(rawValue: text)?.rawValue
        case .provider: CloudProvider(rawValue: text)?.rawValue
        }
    }

    func connections() async -> [Connection] {
        let off = Set(core.disabledSkills)
        let apps = await core.appConnector.current().flatMap { map in map.commands.map { Connection(kind: .app, name: "\(map.bundleID)/\($0.name)", enabled: $0.enabled, detail: map.appName) } }
        return core.mcpServers.map { Connection(kind: .mcp, name: $0.name, enabled: $0.enabled, detail: $0.transport.rawValue) }
            + core.skillCatalog.map { Connection(kind: .skill, name: $0.name, enabled: !off.contains($0.name)) }
            + PersonalSource.allCases.map { Connection(kind: .source, name: $0.rawValue, enabled: core.settingsFile.value.sources.isOn($0)) }
            + apps
    }

    func setConnection(_ kind: Connection.Kind, _ name: String, enabled: Bool) async throws {
        switch kind {
        case .mcp: try await core.setMCPEnabled(name, enabled)
        case .skill: try await core.setSkillEnabled(name, enabled)
        case .source:
            guard let source = PersonalSource(rawValue: name) else { throw ChatError.invalidRequest("No source is named \(name).") }
            try core.setSources { $0.set(source, on: enabled) }
        case .app:
            let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw ChatError.invalidRequest("An app command is named bundle id/command.") }
            try await core.setAppCommandEnabled(parts[1], enabled: enabled, bundleID: parts[0])
        }
    }
}
