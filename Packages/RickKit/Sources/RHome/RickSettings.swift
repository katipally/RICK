import Foundation

/// Contents of `settings.json`. Missing keys take defaults; unknown keys are ignored.
public struct RickSettings: Codable, Sendable, Equatable {
    public var sessionGapMinutes = 30
    public var localReplyTokens = 512
    public var customInstructions = ""
    public var computerUseEnabled = false
    public var visualComputerUseEnabled = false
    public var disabledSkills: [String] = []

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
