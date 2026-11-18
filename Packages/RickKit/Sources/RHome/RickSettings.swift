import Foundation

/// How Rick treats an approval. `askOnce` asks the first time and remembers an "Always allow"; `auto` allows everything except what `Hardline` blocks.
public enum ApprovalMode: String, Codable, Sendable, CaseIterable { case askOnce, auto }

/// Contents of `settings.json`. Missing keys take defaults; unknown top-level keys are kept when the file is rewritten.
public struct RickSettings: Codable, Sendable, Equatable {
    /// Idle minutes after which a new conversation starts; 0 keeps one conversation per day.
    public var sessionGapMinutes = 0
    /// The hour a day's chat begins, so late nights stay in the same chat. Clamped to 0...12.
    public var dayStartHour = 4
    public var customInstructions = ""
    public var disabledSkills: [String] = []
    /// `tool.action` keys the user chose to stop being asked about.
    public var alwaysAllow: [String] = []
    /// `tool.action` keys the user chose to refuse without asking, the mirror of `alwaysAllow`.
    public var neverAllow: [String] = []
    /// Bundle IDs of apps Rick asks about on every computer-use action, in addition to its built-in list of password managers, banks, brokerages and crypto apps. Never remembered.
    public var sensitiveApps: [String] = []
    /// `auto` (the default) never prompts in an attended turn, including for computer use, so Settings says plainly what it risks. `askOnce` prompts for an action that is not remembered.
    public var approvalMode = ApprovalMode.auto
    /// Hold-to-talk. The microphone and speech prompts wait for the first use, and Accessibility is only needed for the key to work outside Rick.
    public var voiceEnabled = true
    /// `PushToTalkKey` raw value; an unknown one selects Option.
    public var voiceKey = "option"
    /// A closed notch opens by itself when an answer, an error or an approval needs to be seen.
    public var autoOpenOnAnswer = false
    /// Lets the chat browser start from a copy of the user's browser logins. Off until the user agrees; turning it off deletes the copy.
    public var browserUseRealProfile = false
    /// Browsers by name whose logins may be copied. Nil means the one Rick would use by default, as before this was a choice.
    public var browserConsent: [String]?
    /// Browsers by extension key (`chrome`, `edge`, `brave`) whose own window Rick may drive through its extension.
    public var browserExtension: [String] = []
    /// Where a reply may be generated, tried in order: `local`, `pcc`, `auto` (every provider with a key and consent), or a provider's name with an optional model such as `anthropic:claude-sonnet-5-5`.
    /// An entry that names none of these is ignored, so nothing leaves this Mac unasked.
    public var modelChain = ["local"]
    /// Providers the user agreed may receive their messages, files and screenshots. Sending to a provider needs its entry here.
    public var cloudConsent: [String] = []
    /// Model id per cloud provider; a provider without an entry uses its default.
    public var cloudModels: [String: String] = [:]
    /// Where a kind of side job runs, by slot (`fast` for summaries, reviews and crew judging, `vision` for reading screens and pictures, `voice` for spoken turns): `same` as the chat, `local`, `pcc`, or a provider with an optional model such as `anthropic:claude-sonnet-5-5`.
    /// A slot without an entry, or with anything else, means `same`.
    public var auxModels: [String: String] = [:]
    /// Where a crew helper's own turn runs, by role (`research`, `mail`, `mac`, `coder`), in the form of an `auxModels` value. A role without an entry follows the `fast` slot.
    public var crewModels: [String: String] = [:]
    /// The most background tasks, crew helpers and routine runs working at once, clamped to 1...32. The rest wait for a slot.
    public var fanOutLimit = 4
    /// Wall time a long job may use in all, in minutes, clamped to 1...1440, unless its start names another.
    public var longJobMinutes = 30
    /// Server address per cloud provider; only `custom` reads it, since every other provider has a fixed one.
    public var cloudBaseURLs: [String: String] = [:]
    /// Thinking level per provider (`anthropic`, `google`, ...): `default`, `off`, `low`, `medium` or `high`. A missing entry or `default` sends nothing extra.
    public var reasoningEffort: [String: String] = [:]
    /// Where pictures are made: `off`, `openai`, `google`, `openrouter` or `apple`.
    public var imageOutput = "off"
    /// Image model per `imageOutput` choice; a choice without an entry uses its default.
    public var imageOutputModels: [String: String] = [:]
    /// Lets a script, such as the benchmark runner, allow an approval through `rick approve`. Off until the person turns it on in Settings, because any program of theirs could then allow actions.
    public var scriptsMayAnswerApprovals = false
    /// "Let Rick control apps": Rick operates apps for the person, in the background first and with the real pointer when an app ignores that.
    /// On unless the person turns it off, and then Rick refuses to operate apps. The retired `computer_real_pointer` is ignored.
    public var appControl = true
    /// Rick waits a few seconds before an outward action the person already allowed, such as a send, and shows a Cancel. Chat only; tasks and routines have no one to cancel.
    public var cancelWindow = true
    /// Every chat turn carries a line naming the front app, its window, its selected text and a browser's page address, and a spoken turn may carry a screenshot of that window. Sensitive apps share their name only.
    public var frontContext = true
    /// File search also finds words inside documents.
    public var searchInsideFiles = true
    /// Starts listening without holding the key: a tap of the push-to-talk key.
    public var handsFreeEnabled = false
    /// The only supported value is `tap`, a tap of the push-to-talk key.
    public var handsFreeTrigger = "tap"
    /// Silence that ends a spoken message, clamped to 500...2000.
    public var endpointMs = 850
    /// How long Rick waits for you to start talking once it opens the microphone itself, clamped to 3...15.
    public var conversationWindowSeconds = 8
    /// Rick says what a long task is doing while it works.
    public var spokenProgress = true
    /// A finished background task's result is read aloud.
    public var speakTaskResults = true
    /// A background task that ends, fails or needs you posts a notification while the notch is closed.
    public var notifyTaskUpdates = true
    /// Speaking over Rick cuts it off and starts listening.
    public var bargeInEnabled = false
    /// A small companion follows the cursor while Rick listens and works.
    public var cursorCompanion = true
    /// A suggestion Rick shows on its own is also read aloud.
    public var speakProactive = true
    /// First-run setup has been finished or closed, so it does not open again by itself.
    public var onboardingCompleted = false
    /// Audit rows older than this many days are dropped, clamped to 1...3650.
    public var auditRetentionDays = 90
    /// Undo entries and their saved file copies older than this many days are dropped, clamped to 1...3650.
    public var undoRetentionDays = 30
    /// After a reply, Rick may offer to remember a lasting fact you stated about yourself. Each one asks first.
    public var memorySuggestions = true
    /// Rick saves low-stakes facts you state about yourself without asking, and keeps lessons from your corrections. Health, money, legal, home location and other people's private details still ask. Each one can be undone.
    public var learnAutomatically = true
    /// Meetings may be offered for recording. Off until the person turns it on; each meeting still asks first.
    public var meetingsEnabled = false
    /// Meeting audio, transcripts and summaries older than this many days are dropped, clamped to 1...365.
    public var meetingsRetentionDays = 14
    /// When Sentinel asks before a request leaves for a domain you have not allowed.
    public var sentinelMode = SentinelMode.background
    /// Domains, and their subdomains, that Sentinel lets through without asking.
    public var sentinelAllow: [String] = []
    /// Domains, and their subdomains, that Sentinel always refuses.
    public var sentinelBlock: [String] = []
    /// Rick's unprompted nudges, briefs and quiet hours.
    public var proactive = ProactiveSettings()
    /// Personal sources Rick learns from, all off until chosen.
    public var sources = SourcesSettings()
    public var dictation = DictationSettings()
    /// Keys this version does not know, as JSON fragments, so a hand-added key survives a rewrite.
    private var unknown: [String: Data] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sessionGapMinutes, customInstructions, disabledSkills, alwaysAllow, neverAllow, sensitiveApps, approvalMode, voiceEnabled, voiceKey, autoOpenOnAnswer, browserUseRealProfile, browserConsent, browserExtension, modelChain, cloudConsent, cloudModels, auxModels, reasoningEffort, imageOutput, imageOutputModels, scriptsMayAnswerApprovals, appControl, cancelWindow, frontContext, searchInsideFiles, handsFreeEnabled, handsFreeTrigger, endpointMs, conversationWindowSeconds, spokenProgress, speakTaskResults, notifyTaskUpdates, bargeInEnabled, cursorCompanion, speakProactive, onboardingCompleted, auditRetentionDays, undoRetentionDays, memorySuggestions, meetingsEnabled, meetingsRetentionDays
        case sentinelMode, sentinelAllow, sentinelBlock
        case learnAutomatically
        case crewModels, fanOutLimit, longJobMinutes
    case proactive
        case sources
        case dictation
        case dayStartHour
        /// Spelled the way `convertFromSnakeCase` reads `cloud_base_urls`, which would not match `URLs`.
        case cloudBaseURLs = "cloudBaseUrls"
    }
    /// The top-level keys of `settings.json`, snake_case, for a check that every one has a row in `SettingsSchema`.
    public static var keyNames: [String] { CodingKeys.allCases.map { IgnoredKeys.snakeCased($0.rawValue) } }

    /// Read only to carry an older file forward; never written.
    private enum LegacyKeys: String, CodingKey { case route, fallbackToLocal, helperModel, imageRoute }
    /// Switches that no longer exist; a rewrite drops them.
    private static let retiredKeys: Set<String> = ["computerUseEnabled", "visualComputerUseEnabled", "deepMode", "model", "computerRealPointer", "contextTokens", "semanticSearch", "contentFolders", "indexOnBattery", "voiceBargeIn", "screenContextEnabled", "voiceLogEnabled", "askHotkey", "askHotkeyEnabled", "shellSandbox", "spotlightIndex", "sandboxEnabled", "sandboxImage", "sandboxMaxVms", "sandboxKeepVms", "sandboxLumeUrl", "sandboxSharedFolder", "localReplyTokens", "modelIdleMinutes", "wakeWordEnabled", "naturalVoice", "timelineEnabled", "timelinePaused", "timelineRetentionDays", "timelineExcludedApps", "timelineRedactEmails", "timelinePowerProfile", "timelineCloudAccess", "timelineSiteIcons", "timelineDigest", "timelineCaptions", "route", "fallbackToLocal", "helperModel", "imageRoute"]

    public init() {}

    /// Every property starts at its default, so a key that is missing, null or of the wrong type leaves only that property alone.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&sessionGapMinutes, .sessionGapMinutes)
        sessionGapMinutes = min(max(sessionGapMinutes, 0), 10_080)
        // A file from before days were a choice holds the old default of 30, which becomes the new default; the key only exists once this version has written the file.
        if !c.contains(.dayStartHour), sessionGapMinutes == 30 { sessionGapMinutes = 0 }
        try c.fill(&dayStartHour, .dayStartHour)
        dayStartHour = min(max(dayStartHour, 0), 12)
        try c.fill(&customInstructions, .customInstructions)
        try c.fill(&disabledSkills, .disabledSkills)
        try c.fill(&alwaysAllow, .alwaysAllow)
        try c.fill(&neverAllow, .neverAllow)
        try c.fill(&sensitiveApps, .sensitiveApps)
        c.fillRaw(&approvalMode, .approvalMode)
        try c.fill(&voiceEnabled, .voiceEnabled)
        try c.fill(&voiceKey, .voiceKey)
        try c.fill(&autoOpenOnAnswer, .autoOpenOnAnswer)
        try c.fill(&browserUseRealProfile, .browserUseRealProfile)
        try c.fill(&browserConsent, .browserConsent)
        try c.fill(&browserExtension, .browserExtension)
        try c.fill(&modelChain, .modelChain)
        if !c.contains(.modelChain) { try migrateRouting(from: decoder.container(keyedBy: LegacyKeys.self)) }
        try c.fill(&cloudConsent, .cloudConsent)
        try c.fill(&cloudModels, .cloudModels)
        try c.fill(&auxModels, .auxModels)
        try c.fill(&crewModels, .crewModels)
        try c.fill(&fanOutLimit, .fanOutLimit)
        fanOutLimit = min(max(fanOutLimit, 1), 32)
        try c.fill(&longJobMinutes, .longJobMinutes)
        longJobMinutes = min(max(longJobMinutes, 1), 1440)
        try c.fill(&cloudBaseURLs, .cloudBaseURLs)
        try c.fill(&reasoningEffort, .reasoningEffort)
        try c.fill(&imageOutput, .imageOutput)
        try c.fill(&imageOutputModels, .imageOutputModels)
        try c.fill(&scriptsMayAnswerApprovals, .scriptsMayAnswerApprovals)
        try c.fill(&appControl, .appControl)
        try c.fill(&cancelWindow, .cancelWindow)
        try c.fill(&frontContext, .frontContext)
        try c.fill(&searchInsideFiles, .searchInsideFiles)
        try c.fill(&handsFreeEnabled, .handsFreeEnabled)
        try c.fill(&handsFreeTrigger, .handsFreeTrigger)
        try c.fill(&endpointMs, .endpointMs)
        endpointMs = min(max(endpointMs, 500), 2000)
        try c.fill(&conversationWindowSeconds, .conversationWindowSeconds)
        conversationWindowSeconds = min(max(conversationWindowSeconds, 3), 15)
        try c.fill(&spokenProgress, .spokenProgress)
        try c.fill(&speakTaskResults, .speakTaskResults)
        try c.fill(&notifyTaskUpdates, .notifyTaskUpdates)
        try c.fill(&bargeInEnabled, .bargeInEnabled)
        try c.fill(&cursorCompanion, .cursorCompanion)
        try c.fill(&speakProactive, .speakProactive)
        try c.fill(&onboardingCompleted, .onboardingCompleted)
        try c.fill(&auditRetentionDays, .auditRetentionDays)
        auditRetentionDays = min(max(auditRetentionDays, 1), 3650)
        try c.fill(&undoRetentionDays, .undoRetentionDays)
        undoRetentionDays = min(max(undoRetentionDays, 1), 3650)
        try c.fill(&memorySuggestions, .memorySuggestions)
        try c.fill(&learnAutomatically, .learnAutomatically)
        c.fillRaw(&sentinelMode, .sentinelMode)
        try c.fill(&sentinelAllow, .sentinelAllow)
        try c.fill(&sentinelBlock, .sentinelBlock)
        try c.fill(&proactive, .proactive)
        try c.fill(&sources, .sources)
        try c.fill(&dictation, .dictation)
        try c.fill(&meetingsEnabled, .meetingsEnabled)
        try c.fill(&meetingsRetentionDays, .meetingsRetentionDays)
        meetingsRetentionDays = min(max(meetingsRetentionDays, 1), 365)
    }

    /// A file from before the chain held one `route`, a switch for local as the last resort, and a choice each for side jobs and images.
    private mutating func migrateRouting(from old: KeyedDecodingContainer<LegacyKeys>) throws {
        let route = try old.decodeIfPresent(String.self, forKey: .route) ?? "local"
        let keepsLocal = try old.decodeIfPresent(Bool.self, forKey: .fallbackToLocal) ?? true
        modelChain = route == "local" ? ["local"] : [route] + (keepsLocal ? ["local"] : [])
        if let helper = try old.decodeIfPresent(String.self, forKey: .helperModel), helper != "same" { auxModels["fast"] = helper }
        switch try old.decodeIfPresent(String.self, forKey: .imageRoute) ?? "same" {
        case "same": break
        case "apple": auxModels["vision"] = "local"
        case let provider: auxModels["vision"] = provider
        }
    }

    public static func decode(_ data: Data) throws -> RickSettings {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var settings = try IgnoredKeys.$current.withValue(IgnoredKeys.current ?? IgnoredKeys()) { try decoder.decode(RickSettings.self, from: data) }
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

/// Collects the keys a tolerant decode reset to defaults. Task-local so the nested settings structs report without a signature change.
final class IgnoredKeys: @unchecked Sendable {
    @TaskLocal static var current: IgnoredKeys?
    private(set) var paths: [String] = []

    func note(_ path: [any CodingKey], _ key: any CodingKey) {
        let name = (path + [key]).map { Self.snakeCased($0.stringValue) }.joined(separator: ".")
        if !paths.contains(name) { paths.append(name) }
    }

    /// The spelling a person types in the JSON file.
    static func snakeCased(_ name: String) -> String {
        name.reduce(into: "") { $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1) }
    }
}

extension KeyedDecodingContainer {
    func fill<T: Decodable>(_ value: inout T, _ key: Key) throws {
        do { if let decoded = try decodeIfPresent(T.self, forKey: key) { value = decoded } } catch { IgnoredKeys.current?.note(codingPath, key) }
    }

    /// A raw-value enum stored as a string; anything else keeps the default.
    func fillRaw<T: RawRepresentable>(_ value: inout T, _ key: Key) where T.RawValue == String {
        guard contains(key), (try? decodeNil(forKey: key)) == false else { return }
        if let raw = try? decode(String.self, forKey: key), let parsed = T(rawValue: raw) { value = parsed } else { IgnoredKeys.current?.note(codingPath, key) }
    }
}
