import Foundation

/// How Rick treats an approval. `askOnce` asks the first time and remembers an "Always allow"; `auto` allows everything except what `Hardline` blocks.
public enum ApprovalMode: String, Codable, Sendable, CaseIterable { case askOnce, auto }

/// How hard Time Travel works. `auto` follows the power source, Low Power Mode and the thermal state; the others pin one setting.
public enum TimelinePowerProfile: String, Codable, Sendable, CaseIterable { case auto, performance, balanced, saver }

/// Contents of `settings.json`. Missing keys take defaults; unknown top-level keys are kept when the file is rewritten.
public struct RickSettings: Codable, Sendable, Equatable {
    public var sessionGapMinutes = 30
    public var localReplyTokens = 512
    public var customInstructions = ""
    public var disabledSkills: [String] = []
    /// `tool.action` keys the user chose to stop being asked about.
    public var alwaysAllow: [String] = []
    /// Bundle IDs of apps Rick asks about on every computer-use action, in addition to its built-in list of password managers, banks, brokerages and crypto apps. Never remembered.
    public var sensitiveApps: [String] = []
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
    public var autoOpenOnAnswer = false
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
    /// Where side jobs run that need no chat: `same` as the chat, `local`, `pcc`, or `provider:model` such as `anthropic:claude-sonnet-5-5`. Anything else means `same`.
    public var helperModel = "same"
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
    /// Runs shell commands Rick has been allowed to run under `sandbox-exec`: writes only in the working folder and temp folders, no network unless the command needs it. Off until the person turns it on.
    public var shellSandbox = false
    /// Pixel actions in an app may bring it forward and use the user's own pointer. Written `computer_real_pointer` in the file.
    public var computerRealPointer = true
    /// File search also finds words inside documents.
    public var searchInsideFiles = true
    /// Starts listening without holding the key: a tap of the push-to-talk key.
    public var handsFreeEnabled = false
    /// The only supported value is `tap`, a tap of the push-to-talk key.
    public var handsFreeTrigger = "tap"
    /// Silence that ends a spoken message, clamped to 500...2000.
    public var endpointMs = 850
    /// How long Rick waits for you to start talking once it opens the microphone itself, clamped to 3...15.
    public var conversationWindowSeconds = 6
    /// Rick says what a long task is doing while it works.
    public var spokenProgress = true
    /// A finished background task's result is read aloud.
    public var speakTaskResults = true
    /// A background task that ends, fails or needs you posts a notification while the notch is closed.
    public var notifyTaskUpdates = true
    /// Saying "Hey Rick" starts listening. The microphone stays open on this Mac, and nothing is transcribed until someone speaks.
    public var wakeWordEnabled = false
    /// Speaking over Rick cuts it off and starts listening. Only applies with conversation mode on.
    public var bargeInEnabled = false
    /// First-run setup has been finished or closed, so it does not open again by itself.
    public var onboardingCompleted = false
    /// Audit rows older than this many days are dropped, clamped to 1...3650.
    public var auditRetentionDays = 90
    /// Undo entries and their saved file copies older than this many days are dropped, clamped to 1...3650.
    public var undoRetentionDays = 30
    /// Time Travel keeps screenshots and the text on them. Off until the person turns it on.
    public var timelineEnabled = false
    /// Capture is held by the person; persisted so a relaunch does not resume it silently.
    public var timelinePaused = false
    /// Stills, video chunks and their text older than this many days are dropped, clamped to 1...365.
    public var timelineRetentionDays = 14
    /// Bundle IDs of apps Time Travel never captures, in addition to Rick and the built-in sensitive apps.
    public var timelineExcludedApps: [String] = []
    /// Email addresses on screen are replaced before the text is stored.
    public var timelineRedactEmails = false
    /// How often Time Travel captures and how much it saves per frame. `auto` picks from the power source, Low Power Mode and the thermal state.
    public var timelinePowerProfile = TimelinePowerProfile.auto
    /// Lets the model read the timeline on a turn that could be answered off this Mac. Each read still asks.
    public var timelineCloudAccess = false
    /// Time Travel asks a site you visited for its own icon, over https, to label the timeline. Never a third-party service.
    public var timelineSiteIcons = true
    /// While Time Travel is on, Apple's on-device model reads each closed hour of redacted screen text for deadlines, promises, people, projects and open loops, and a model-free check watches for the same error coming back. Nothing leaves this Mac.
    public var timelineDigest = true
    /// With the digest on, Apple's on-device model also looks at an occasional screenshot of a window that shows little text, and the one or two sentences it writes join the digest and search. Nothing leaves this Mac.
    public var timelineCaptions = true
    /// Chat titles and saved facts are added to Spotlight, so Mac-wide search shows them. Off until the person turns it on, since both can be private.
    public var spotlightIndex = false
    /// After a reply, Rick may offer to remember a lasting fact you stated about yourself. Each one asks first.
    public var memorySuggestions = true
    /// Meetings may be offered for recording. Off until the person turns it on; each meeting still asks first.
    public var meetingsEnabled = false
    /// Meeting audio, transcripts and summaries older than this many days are dropped, clamped to 1...365.
    public var meetingsRetentionDays = 14
    /// Delegated tasks may run in a throwaway macOS VM. Off until the person turns it on; turning it on also lets Rick start `lume serve` when it is not running.
    public var sandboxEnabled = false
    /// The golden image every task VM is cloned from: a lume image reference such as `macos:26`, or `registry/organization/name:tag`. It must run cua-spacesd, as the `ghcr.io/trycua/macos` images do.
    public var sandboxImage = "ghcr.io/trycua/macos:26"
    /// Task VMs that may run at once, clamped to 1...2 because macOS licensing and Virtualization.framework allow two macOS guests per Mac.
    public var sandboxMaxVMs = 2
    /// A finished task's VM is kept (stopped, renamed) instead of deleted.
    public var sandboxKeepVMs = false
    /// Where `lume serve` listens. Only this Mac's loopback is used.
    public var sandboxLumeURL = "http://localhost:7777"
    /// A folder on this Mac that task VMs see read-only. Nil shares nothing.
    public var sandboxSharedFolder: String?
    /// When Sentinel asks before a request leaves for a domain you have not allowed.
    public var sentinelMode = SentinelMode.background
    /// Domains, and their subdomains, that Sentinel lets through without asking.
    public var sentinelAllow: [String] = []
    /// Domains, and their subdomains, that Sentinel always refuses.
    public var sentinelBlock: [String] = []
    /// Rick's unprompted nudges, briefs and quiet hours.
    public var proactive = ProactiveSettings()
    /// Keys this version does not know, as JSON fragments, so a hand-added key survives a rewrite.
    private var unknown: [String: Data] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sessionGapMinutes, localReplyTokens, customInstructions, disabledSkills, alwaysAllow, sensitiveApps, approvalMode, modelIdleMinutes, voiceEnabled, voiceKey, naturalVoice, autoOpenOnAnswer, browserUseRealProfile, browserConsent, route, cloudConsent, cloudModels, helperModel, fallbackToLocal, reasoningEffort, imageRoute, imageOutput, imageOutputModels, scriptsMayAnswerApprovals, shellSandbox, computerRealPointer, searchInsideFiles, handsFreeEnabled, handsFreeTrigger, endpointMs, conversationWindowSeconds, spokenProgress, speakTaskResults, notifyTaskUpdates, wakeWordEnabled, bargeInEnabled, onboardingCompleted, auditRetentionDays, undoRetentionDays, timelineEnabled, timelinePaused, timelineRetentionDays, timelineExcludedApps, timelineRedactEmails, timelinePowerProfile, timelineCloudAccess, timelineSiteIcons, timelineDigest, timelineCaptions, spotlightIndex, memorySuggestions, meetingsEnabled, meetingsRetentionDays
        case sandboxEnabled, sandboxImage, sandboxSharedFolder
        case sentinelMode, sentinelAllow, sentinelBlock
    case proactive
        /// Spelled the way `convertFromSnakeCase` reads `sandbox_max_vms`, `sandbox_keep_vms` and `sandbox_lume_url`.
        case sandboxMaxVMs = "sandboxMaxVms", sandboxKeepVMs = "sandboxKeepVms", sandboxLumeURL = "sandboxLumeUrl"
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
        try c.fill(&sensitiveApps, .sensitiveApps)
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
        try c.fill(&helperModel, .helperModel)
        try c.fill(&cloudBaseURLs, .cloudBaseURLs)
        try c.fill(&fallbackToLocal, .fallbackToLocal)
        try c.fill(&reasoningEffort, .reasoningEffort)
        try c.fill(&imageRoute, .imageRoute)
        try c.fill(&imageOutput, .imageOutput)
        try c.fill(&imageOutputModels, .imageOutputModels)
        try c.fill(&scriptsMayAnswerApprovals, .scriptsMayAnswerApprovals)
        try c.fill(&shellSandbox, .shellSandbox)
        try c.fill(&computerRealPointer, .computerRealPointer)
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
        try c.fill(&wakeWordEnabled, .wakeWordEnabled)
        try c.fill(&bargeInEnabled, .bargeInEnabled)
        try c.fill(&onboardingCompleted, .onboardingCompleted)
        try c.fill(&auditRetentionDays, .auditRetentionDays)
        auditRetentionDays = min(max(auditRetentionDays, 1), 3650)
        try c.fill(&undoRetentionDays, .undoRetentionDays)
        undoRetentionDays = min(max(undoRetentionDays, 1), 3650)
        try c.fill(&timelineEnabled, .timelineEnabled)
        try c.fill(&timelinePaused, .timelinePaused)
        try c.fill(&timelineRetentionDays, .timelineRetentionDays)
        timelineRetentionDays = min(max(timelineRetentionDays, 1), 365)
        try c.fill(&timelineExcludedApps, .timelineExcludedApps)
        try c.fill(&timelineRedactEmails, .timelineRedactEmails)
        if let profile = try c.decodeIfPresent(String.self, forKey: .timelinePowerProfile).flatMap(TimelinePowerProfile.init) { timelinePowerProfile = profile }
        try c.fill(&timelineCloudAccess, .timelineCloudAccess)
        try c.fill(&timelineSiteIcons, .timelineSiteIcons)
        try c.fill(&timelineDigest, .timelineDigest)
        try c.fill(&timelineCaptions, .timelineCaptions)
        try c.fill(&spotlightIndex, .spotlightIndex)
        try c.fill(&memorySuggestions, .memorySuggestions)
        try c.fill(&sandboxEnabled, .sandboxEnabled)
        try c.fill(&sandboxImage, .sandboxImage)
        try c.fill(&sandboxMaxVMs, .sandboxMaxVMs)
        sandboxMaxVMs = min(max(sandboxMaxVMs, 1), 2)
        try c.fill(&sandboxKeepVMs, .sandboxKeepVMs)
        try c.fill(&sandboxLumeURL, .sandboxLumeURL)
        try c.fill(&sandboxSharedFolder, .sandboxSharedFolder)
        if let mode = try c.decodeIfPresent(String.self, forKey: .sentinelMode).flatMap(SentinelMode.init) { sentinelMode = mode }
        try c.fill(&sentinelAllow, .sentinelAllow)
        try c.fill(&sentinelBlock, .sentinelBlock)
        try c.fill(&proactive, .proactive)
        try c.fill(&meetingsEnabled, .meetingsEnabled)
        try c.fill(&meetingsRetentionDays, .meetingsRetentionDays)
        meetingsRetentionDays = min(max(meetingsRetentionDays, 1), 365)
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
