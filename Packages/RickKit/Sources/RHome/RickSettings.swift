import Foundation

/// How Rick treats an approval. `askOnce` asks the first time and remembers an "Always allow"; `auto` allows everything except what `Hardline` blocks.
public enum ApprovalMode: String, Codable, Sendable, CaseIterable { case askOnce, auto }

/// Contents of `settings.json`. Missing keys take defaults; unknown top-level keys are kept when the file is rewritten.
public struct RickSettings: Codable, Sendable, Equatable {
    public var sessionGapMinutes = 30
    public var localReplyTokens = 512
    public var customInstructions = ""
    public var disabledSkills: [String] = []
    /// `tool.action` keys the user chose to stop being asked about.
    public var alwaysAllow: [String] = []
    /// `askOnce` (the default) prompts for an action that is not remembered. `auto` never prompts, so Settings says plainly what it risks.
    public var approvalMode = ApprovalMode.askOnce
    /// Idle time after which the session kept for the next turn is released.
    public var modelIdleMinutes = 10
    /// Hold-to-talk. Off until chosen so no event monitor or microphone prompt appears unasked.
    public var voiceEnabled = false
    /// `PushToTalkKey` raw value; an unknown one selects Option.
    public var voiceKey = "option"
    /// Speaks with the downloaded neural voice instead of the system one. Off until the voice is downloaded.
    public var naturalVoice = false
    /// A closed notch opens by itself when an answer, an error or an approval needs to be seen.
    public var autoOpenOnAnswer = true
    /// Lets the chat browser start from a copy of the user's browser logins. Off until the user agrees; turning it off deletes the copy.
    public var browserUseRealProfile = false
    /// Browsers by name whose logins may be copied. Nil means the one Rick would use by default, as before this was a choice.
    public var browserConsent: [String]?
    /// Where a reply may be generated: `local`, `auto`, `pcc`, or a cloud provider's name such as `anthropic`. Anything else means `local`, so nothing leaves this Mac unasked.
    public var route = "local"
    /// Providers the user agreed may receive their messages, files and screenshots. Sending to a provider needs its entry here.
    public var cloudConsent: [String] = []
    /// Model id per cloud provider; a provider without an entry uses its default.
    public var cloudModels: [String: String] = [:]
    /// Server address per cloud provider; only `custom` reads it, since every other provider has a fixed one.
    public var cloudBaseURLs: [String: String] = [:]
    /// When the chosen provider fails or cannot be used, the reply is written on this Mac instead.
    public var fallbackToLocal = true
    /// Thinking level per provider (`anthropic`, `google`, ...): `default`, `off`, `low`, `medium` or `high`. A missing entry or `default` sends nothing extra.
    public var reasoningEffort: [String: String] = [:]
    /// Where requests that carry images are read: `same` as the chat when it can see, else Apple Intelligence; `apple`; or a cloud provider's name.
    public var imageRoute = "same"
    /// Where pictures are made: `off`, `openai`, `google`, `openrouter` or `apple`.
    public var imageOutput = "off"
    /// Image model per `imageOutput` choice; a choice without an entry uses its default.
    public var imageOutputModels: [String: String] = [:]
    /// Lets a script, such as the benchmark runner, allow an approval through `rick approve`. Off until the person turns it on in Settings, because any program of theirs could then allow actions.
    public var scriptsMayAnswerApprovals = false
    /// File search also finds words inside documents.
    public var searchInsideFiles = true
    /// Starts listening without holding the key: a tap of the push-to-talk key.
    public var handsFreeEnabled = false
    /// The only supported value is `tap`, a tap of the push-to-talk key.
    public var handsFreeTrigger = "tap"
    /// Silence that ends a spoken message, clamped to 500...2000.
    public var endpointMs = 850
    /// After Rick answers aloud, listening stays open for a follow-up without a key press.
    public var conversationMode = false
    /// How long a follow-up may take to start in conversation mode, clamped to 3...15.
    public var conversationWindowSeconds = 6
    /// Rick says what a long task is doing while it works.
    public var spokenProgress = true
    /// A finished background task's result is read aloud.
    public var speakTaskResults = true
    /// Keys this version does not know, as JSON fragments, so a hand-added key survives a rewrite.
    private var unknown: [String: Data] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sessionGapMinutes, localReplyTokens, customInstructions, disabledSkills, alwaysAllow, approvalMode, modelIdleMinutes, voiceEnabled, voiceKey, naturalVoice, autoOpenOnAnswer, browserUseRealProfile, browserConsent, route, cloudConsent, cloudModels, fallbackToLocal, reasoningEffort, imageRoute, imageOutput, imageOutputModels, scriptsMayAnswerApprovals, searchInsideFiles, handsFreeEnabled, handsFreeTrigger, endpointMs, conversationMode, conversationWindowSeconds, spokenProgress, speakTaskResults
        /// Spelled the way `convertFromSnakeCase` reads `cloud_base_urls`, which would not match `URLs`.
        case cloudBaseURLs = "cloudBaseUrls"
    }
    /// Switches that no longer exist; a rewrite drops them.
    private static let retiredKeys: Set<String> = ["computerUseEnabled", "visualComputerUseEnabled", "deepMode", "model", "contextTokens", "semanticSearch", "contentFolders", "indexOnBattery", "voiceBargeIn", "screenContextEnabled", "voiceLogEnabled", "askHotkey", "askHotkeyEnabled"]

    public init() {}

    /// Every property starts at its default, so a key that is missing, or null, simply leaves it alone. A key of the wrong type still throws.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&sessionGapMinutes, .sessionGapMinutes)
        try c.fill(&localReplyTokens, .localReplyTokens)
        try c.fill(&customInstructions, .customInstructions)
        try c.fill(&disabledSkills, .disabledSkills)
        try c.fill(&alwaysAllow, .alwaysAllow)
        if let mode = try c.decodeIfPresent(String.self, forKey: .approvalMode).flatMap(ApprovalMode.init) { approvalMode = mode }
        try c.fill(&modelIdleMinutes, .modelIdleMinutes)
        try c.fill(&voiceEnabled, .voiceEnabled)
        try c.fill(&voiceKey, .voiceKey)
        try c.fill(&naturalVoice, .naturalVoice)
        try c.fill(&autoOpenOnAnswer, .autoOpenOnAnswer)
        try c.fill(&browserUseRealProfile, .browserUseRealProfile)
        try c.fill(&browserConsent, .browserConsent)
        try c.fill(&route, .route)
        try c.fill(&cloudConsent, .cloudConsent)
        try c.fill(&cloudModels, .cloudModels)
        try c.fill(&cloudBaseURLs, .cloudBaseURLs)
        try c.fill(&fallbackToLocal, .fallbackToLocal)
        try c.fill(&reasoningEffort, .reasoningEffort)
        try c.fill(&imageRoute, .imageRoute)
        try c.fill(&imageOutput, .imageOutput)
        try c.fill(&imageOutputModels, .imageOutputModels)
        try c.fill(&scriptsMayAnswerApprovals, .scriptsMayAnswerApprovals)
        try c.fill(&searchInsideFiles, .searchInsideFiles)
        try c.fill(&handsFreeEnabled, .handsFreeEnabled)
        try c.fill(&handsFreeTrigger, .handsFreeTrigger)
        try c.fill(&endpointMs, .endpointMs)
        endpointMs = min(max(endpointMs, 500), 2000)
        try c.fill(&conversationMode, .conversationMode)
        try c.fill(&conversationWindowSeconds, .conversationWindowSeconds)
        conversationWindowSeconds = min(max(conversationWindowSeconds, 3), 15)
        try c.fill(&spokenProgress, .spokenProgress)
        try c.fill(&speakTaskResults, .speakTaskResults)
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

private extension KeyedDecodingContainer {
    func fill<T: Decodable>(_ value: inout T, _ key: Key) throws {
        if let decoded = try decodeIfPresent(T.self, forKey: key) { value = decoded }
    }
}
