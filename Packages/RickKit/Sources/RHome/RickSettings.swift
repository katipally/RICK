import Foundation

/// Contents of `settings.json`. Missing keys take defaults; unknown top-level keys are kept when the file is rewritten.
public struct RickSettings: Codable, Sendable, Equatable {
    public var sessionGapMinutes = 30
    public var localReplyTokens = 512
    public var customInstructions = ""
    public var disabledSkills: [String] = []
    /// `tool.action` keys the user chose to stop being asked about.
    public var alwaysAllow: [String] = []
    /// Catalog id of the chat model, including Apple and Gemma choices.
    public var model = "gemma4-e2b"
    /// Overrides the catalog context limit for downloaded models.
    public var contextTokens: Int?
    /// Idle time after which a loaded model is released.
    public var modelIdleMinutes = 10
    /// Hold-to-talk. Off until chosen so no event monitor or microphone prompt appears unasked.
    public var voiceEnabled = false
    /// `PushToTalkKey` raw value; an unknown one selects Option.
    public var voiceKey = "option"
    /// A closed notch opens by itself when an answer, an error or an approval needs to be seen.
    public var autoOpenOnAnswer = true
    /// Lets the chat browser start from a copy of the user's browser logins. Off until the user agrees; turning it off deletes the copy.
    public var browserUseRealProfile = false
    /// Browsers by name whose logins may be copied. Nil means the one Rick would use by default, as before this was a choice.
    public var browserConsent: [String]?
    /// Where a reply may be generated: `local`, `auto`, `pcc`, `anthropic` or `google`. Anything else means `local`, so nothing leaves this Mac unasked.
    public var route = "local"
    /// Providers the user agreed may receive their messages, files and screenshots. Sending to a provider needs its entry here.
    public var cloudConsent: [String] = []
    /// Model id per cloud provider; a provider without an entry uses its default.
    public var cloudModels: [String: String] = [:]
    /// Lets a script, such as the benchmark runner, allow an approval through `rick approve`. Off until the person turns it on in Settings, because any program of theirs could then allow actions.
    public var scriptsMayAnswerApprovals = false
    /// Keys this version does not know, as JSON fragments, so a hand-added key survives a rewrite.
    private var unknown: [String: Data] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sessionGapMinutes, localReplyTokens, customInstructions, disabledSkills, alwaysAllow, model, contextTokens, modelIdleMinutes, voiceEnabled, voiceKey, autoOpenOnAnswer, browserUseRealProfile, browserConsent, route, cloudConsent, cloudModels, scriptsMayAnswerApprovals
    }
    /// Switches that no longer exist; a rewrite drops them.
    private static let retiredKeys: Set<String> = ["computerUseEnabled", "visualComputerUseEnabled", "deepMode"]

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
        contextTokens = try c.decodeIfPresent(Int.self, forKey: .contextTokens)
        modelIdleMinutes = try c.decodeIfPresent(Int.self, forKey: .modelIdleMinutes) ?? defaults.modelIdleMinutes
        voiceEnabled = try c.decodeIfPresent(Bool.self, forKey: .voiceEnabled) ?? defaults.voiceEnabled
        voiceKey = try c.decodeIfPresent(String.self, forKey: .voiceKey) ?? defaults.voiceKey
        autoOpenOnAnswer = try c.decodeIfPresent(Bool.self, forKey: .autoOpenOnAnswer) ?? defaults.autoOpenOnAnswer
        browserUseRealProfile = try c.decodeIfPresent(Bool.self, forKey: .browserUseRealProfile) ?? defaults.browserUseRealProfile
        browserConsent = try c.decodeIfPresent([String].self, forKey: .browserConsent)
        route = try c.decodeIfPresent(String.self, forKey: .route) ?? defaults.route
        cloudConsent = try c.decodeIfPresent([String].self, forKey: .cloudConsent) ?? defaults.cloudConsent
        cloudModels = try c.decodeIfPresent([String: String].self, forKey: .cloudModels) ?? defaults.cloudModels
        scriptsMayAnswerApprovals = try c.decodeIfPresent(Bool.self, forKey: .scriptsMayAnswerApprovals) ?? defaults.scriptsMayAnswerApprovals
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

    /// The key as `convertFromSnakeCase` reads it, so `computer_use_enabled` and `computerUseEnabled` are the same setting.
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
