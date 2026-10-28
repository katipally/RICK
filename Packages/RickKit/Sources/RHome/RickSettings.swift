import Foundation

/// Contents of `settings.json`. Missing keys take defaults; unknown top-level keys are kept when the file is rewritten.
public struct RickSettings: Codable, Sendable, Equatable {
    public var sessionGapMinutes = 30
    public var localReplyTokens = 512
    public var customInstructions = ""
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
    /// Keys this version does not know, as JSON fragments, so a hand-added key survives a rewrite.
    private var unknown: [String: Data] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sessionGapMinutes, localReplyTokens, customInstructions, disabledSkills, alwaysAllow, model, deepMode, contextTokens, modelIdleMinutes
    }
    /// Switches that no longer exist; a rewrite drops them.
    private static let retiredKeys: Set<String> = ["computerUseEnabled", "visualComputerUseEnabled"]

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RickSettings()
        sessionGapMinutes = try c.decodeIfPresent(Int.self, forKey: .sessionGapMinutes) ?? defaults.sessionGapMinutes
        localReplyTokens = try c.decodeIfPresent(Int.self, forKey: .localReplyTokens) ?? defaults.localReplyTokens
        customInstructions = try c.decodeIfPresent(String.self, forKey: .customInstructions) ?? defaults.customInstructions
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
        var settings = try decoder.decode(RickSettings.self, from: data)
        let known = Set(CodingKeys.allCases.map(\.rawValue)).union(retiredKeys)
        for (key, value) in (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] where !known.contains(camelCased(key)) {
            settings.unknown[key] = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        }
        return settings
    }

    /// The key as `convertFromSnakeCase` reads it, so `deep_mode` and `deepMode` are the same setting.
    private static func camelCased(_ key: String) -> String {
        guard let first = key.firstIndex(where: { $0 != "_" }), let last = key.lastIndex(where: { $0 != "_" }) else { return key }
        let words = key[first...last].split(separator: "_")
        guard words.count > 1 else { return key }
        return key[..<first] + words[0].lowercased() + words.dropFirst().map(\.capitalized).joined() + key[key.index(after: last)...]
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var object = try JSONSerialization.jsonObject(with: encoder.encode(self)) as? [String: Any] ?? [:]
        for (key, fragment) in unknown { object[key] = try JSONSerialization.jsonObject(with: fragment, options: .fragmentsAllowed) }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}
