import Foundation

/// Contents of `settings.json`. Missing keys take defaults; unknown keys are ignored.
public struct RickSettings: Codable, Sendable, Equatable {
    public var sessionGapMinutes = 30
    public var localReplyTokens = 512
    public var customInstructions = ""
    public var computerUseEnabled = false
    public var visualComputerUseEnabled = false
    public var disabledSkills: [String] = []
    /// `tool.action` keys the user chose to stop being asked about.
    public var alwaysAllow: [String] = []
    /// Catalog id of the chat model: `apple` or `qwen3.5-4b`.
    public var model = "qwen3.5-4b"
    /// Uses the Deep model instead of `model`, when there is memory for it.
    public var deepMode = false
    /// Overrides the catalog context limit for downloaded models.
    public var contextTokens: Int?
    /// Idle time after which a loaded model is released.
    public var modelIdleMinutes = 10

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RickSettings()
        sessionGapMinutes = try c.decodeIfPresent(Int.self, forKey: .sessionGapMinutes) ?? defaults.sessionGapMinutes
        localReplyTokens = try c.decodeIfPresent(Int.self, forKey: .localReplyTokens) ?? defaults.localReplyTokens
        customInstructions = try c.decodeIfPresent(String.self, forKey: .customInstructions) ?? defaults.customInstructions
        computerUseEnabled = try c.decodeIfPresent(Bool.self, forKey: .computerUseEnabled) ?? defaults.computerUseEnabled
        visualComputerUseEnabled = try c.decodeIfPresent(Bool.self, forKey: .visualComputerUseEnabled) ?? defaults.visualComputerUseEnabled
        disabledSkills = try c.decodeIfPresent([String].self, forKey: .disabledSkills) ?? defaults.disabledSkills
        alwaysAllow = try c.decodeIfPresent([String].self, forKey: .alwaysAllow) ?? defaults.alwaysAllow
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        deepMode = try c.decodeIfPresent(Bool.self, forKey: .deepMode) ?? defaults.deepMode
        contextTokens = try c.decodeIfPresent(Int.self, forKey: .contextTokens)
        modelIdleMinutes = try c.decodeIfPresent(Int.self, forKey: .modelIdleMinutes) ?? defaults.modelIdleMinutes
    }

    public static func decode(_ data: Data) throws -> RickSettings {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(RickSettings.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
