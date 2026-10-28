import Foundation
import Observation
import RChat
import RStore

@MainActor @Observable
final class RickCore {
    let database: RickDatabase
    let settings: SettingsStore
    private(set) var modelStatus = AppleFoundationModel.status
    private(set) var modelName = "Apple on-device model"
    private(set) var supportsImages = false
    private(set) var contextSize: Int?
    private(set) var sessionGapMinutes = 30
    private(set) var maxReplyTokens = 512
    private(set) var customInstructions = ""
    var onSessionGapChange: ((Int) -> Void)?

    init(database: RickDatabase) {
        self.database = database
        settings = SettingsStore(db: database)
    }
    func load() async throws {
        sessionGapMinutes = try await settings.get("session_gap_minutes", as: Int.self) ?? 30
        let storedTokens = try await settings.get("local_reply_tokens", as: Int.self) ?? 512
        maxReplyTokens = min(max(storedTokens, 128), 2048)
        customInstructions = try await settings.get("custom_instructions", as: String.self) ?? ""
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
}
