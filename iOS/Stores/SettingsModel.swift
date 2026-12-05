import Foundation
import RHome
import RModels

/// What Settings shows and changes: the device's look, the one model Rick answers with and that model's key.
@MainActor @Observable
final class SettingsModel {
    enum APIKeyState: Equatable { case missing, present(synced: Bool) }

    /// Presentation only, kept on this device. The root view reads the same keys through `@AppStorage`.
    var appearance = AppearanceChoice.system { didSet { UserDefaults.standard.set(appearance.rawValue, forKey: AppearanceChoice.storageKey) } }
    var accent = AccentChoice.blue { didSet { UserDefaults.standard.set(accent.rawValue, forKey: AccentChoice.storageKey) } }
    private(set) var modelName = ""
    private(set) var apiKeyState = APIKeyState.missing
    /// The synced `proactive` settings, for the quiet hours the Mac keeps too.
    private(set) var proactive = ProactiveSettings()

    @ObservationIgnored private var file: ConfigFile<RickSettings>?
    @ObservationIgnored private var keysSynced = false
    @ObservationIgnored private var watcher: Task<Void, Never>?

    /// The provider of the selected `provider:model` setting. Nil for the on-device models and before one is picked.
    var selectedProvider: CloudProvider? { file?.value.model.flatMap(Self.provider(of:)) }

    /// The person's own spellings, which a voice conversation applies to what it heard.
    var voiceDictionary: [String] { file?.value.voiceDictionary ?? [] }

    /// Whether Rick speaks the reply to a message that was dictated. The Mac's Voice switch, which reaches this iPhone with the settings.
    var voiceEnabled: Bool { file?.value.voiceEnabled ?? true }

    /// Whether a turn can start from what is known here: a model is picked and, when its provider needs one, the key is stored.
    var canRunTurn: Bool { !modelName.isEmpty && !(selectedProvider.map { $0.keyRequired && apiKeyState == .missing } ?? false) }

    func attach(settings: ConfigFile<RickSettings>, keysSynced: Bool) {
        file = settings
        self.keysSynced = keysSynced
        let defaults = UserDefaults.standard
        appearance = defaults.string(forKey: AppearanceChoice.storageKey).flatMap(AppearanceChoice.init(rawValue:)) ?? .system
        accent = defaults.string(forKey: AccentChoice.storageKey).flatMap(AccentChoice.init(rawValue:)) ?? .blue
        modelName = Self.name(of: settings.value.model)
        proactive = settings.value.proactive
    }

    /// Follows the settings file, so a model picked on the Mac shows here after the next sync. Event driven; no timer.
    func start() {
        guard let file, watcher == nil else { return }
        watcher = Task { [self] in
            for await _ in file.changes() {
                let name = Self.name(of: file.value.model)
                if name != modelName { modelName = name }
                if file.value.proactive != proactive { proactive = file.value.proactive }
                await refresh()
            }
        }
    }

    /// The key is read off the main actor, since the Keychain can block.
    func refresh() async {
        guard file != nil else { return }
        let state = await Self.read(provider: selectedProvider, synced: keysSynced)
        if state != apiKeyState { apiKeyState = state }
    }

    @concurrent private static func read(provider: CloudProvider?, synced: Bool) async -> APIKeyState {
        provider.flatMap { try? CloudProvider.keychain.read($0.rawValue) } != nil ? .present(synced: synced) : .missing
    }

    /// Saves the key and the person's OK to send data to the provider together; a refusal from either leaves nothing half done.
    func setAPIKey(_ key: String, provider: CloudProvider) async throws {
        guard let file else { return }
        let earlier = try await Self.store(key, for: provider)
        do {
            try file.update { $0.cloudConsent.removeAll { $0 == provider.rawValue }; $0.cloudConsent.append(provider.rawValue) }
        } catch {
            await Self.restore(earlier, for: provider)
            throw error
        }
        if provider == selectedProvider { apiKeyState = .present(synced: keysSynced) }
    }

    /// Withdraws the person's OK first, as the Mac's disconnect does, then deletes the key. The key is synced, so the Mac loses it too.
    func removeAPIKey(provider: CloudProvider) async throws {
        guard let file else { return }
        try file.update { $0.cloudConsent.removeAll { $0 == provider.rawValue } }
        try await Self.delete(provider)
        if provider == selectedProvider { apiKeyState = .missing }
    }

    @concurrent private static func delete(_ provider: CloudProvider) async throws {
        try CloudProvider.keychain.delete(provider.rawValue)
    }

    /// The Keychain write, off the main actor. Returns the key it replaced so a failed consent save can put it back.
    @concurrent private static func store(_ key: String, for provider: CloudProvider) async throws -> String? {
        let earlier = try CloudProvider.keychain.read(provider.rawValue)
        try provider.connect(key: key) { _ in }
        return earlier
    }

    @concurrent private static func restore(_ earlier: String?, for provider: CloudProvider) async {
        if let earlier { try? CloudProvider.keychain.save(earlier, for: provider.rawValue) } else { try? CloudProvider.keychain.delete(provider.rawValue) }
    }

    func selectModel(_ setting: String) {
        guard let file else { return }
        do { try file.update { $0.model = setting } } catch { RickLog.error("The model could not be saved: \(error.localizedDescription)") }
        modelName = Self.name(of: setting)
        Task { [self] in await refresh() }
    }

    /// Saved in the synced settings, so the Mac holds its suggestions to the same hours.
    func setProactive(_ change: (inout ProactiveSettings) -> Void) {
        guard let file else { return }
        do { try file.update { change(&$0.proactive) } } catch { RickLog.error("Quiet hours could not be saved: \(error.localizedDescription)") }
        proactive = file.value.proactive
    }

    private static func provider(of setting: String) -> CloudProvider? {
        setting.split(separator: ":", maxSplits: 1).first.flatMap { CloudProvider(rawValue: String($0)) }
    }

    /// `anthropic:claude-sonnet-5-5` reads as its model, and `apple` or `pcc` as themselves.
    private static func name(of setting: String?) -> String {
        guard let setting else { return "" }
        return setting.split(separator: ":", maxSplits: 1).last.map(String.init) ?? setting
    }
}
