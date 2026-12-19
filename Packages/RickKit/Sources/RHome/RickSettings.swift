import Foundation
import os

/// How Rick treats an approval. `askOnce` asks the first time and remembers an "Always allow"; `auto` allows everything except what `Hardline` blocks.
public enum ApprovalMode: String, Codable, Sendable, CaseIterable { case askOnce, auto }

/// Which displays show a notch: every one, the one with a camera notch (or the main display when none has one), or the one holding the front window.
public enum NotchDisplays: String, Codable, Sendable, CaseIterable { case all, notchOrMain, active }

/// Which browser `browse` opens: Rick's own on WebKit, a Chrome window Rick starts, or the person's own browser through its extension.
public enum BrowserEngine: String, Codable, Sendable, CaseIterable { case webKit = "webkit", chrome, own }

/// A system-wide key combination: a virtual key code, Carbon modifier masks, and the key as it was typed, for display.
public struct HotKeySetting: Codable, Sendable, Equatable {
    public var keyCode: Int
    public var modifiers: Int
    public var key: String
    public init(keyCode: Int, modifiers: Int, key: String) { self.keyCode = keyCode; self.modifiers = modifiers; self.key = key }
}

/// Contents of `settings.json`. Missing keys take defaults; unknown top-level keys are kept when the file is rewritten.
public struct RickSettings: Codable, Sendable, Equatable {
    public var customInstructions = ""
    public var disabledSkills: [String] = []
    /// `tool.action` keys the user chose to stop being asked about.
    public var alwaysAllow: [String] = []
    /// `askOnce` (the default) prompts for an action that is not remembered. `auto` never prompts in an attended turn, including for computer use, so Settings says plainly what it risks.
    public var approvalMode = ApprovalMode.askOnce
    /// Hold-to-talk. The microphone and speech prompts wait for the first use, and Accessibility is only needed for the key to work outside Rick.
    public var voiceEnabled = true
    /// `PushToTalkKey` raw value; an unknown one selects Option.
    public var voiceKey = "option"
    /// A tap of the talk key, with no other key pressed, opens the notch to type instead of doing nothing.
    public var voiceTapToType = false
    /// Names and terms the speech engine gets wrong, spelled the way the person wants them.
    public var voiceDictionary: [String] = []
    public static let maxVoiceDictionaryWords = 100
    /// A closed notch opens by itself when an answer, an error or an approval needs to be seen.
    public var autoOpenOnAnswer = false
    /// The displays that show a notch.
    public var notchDisplays = NotchDisplays.all
    /// Resting the pointer on a closed notch opens it. Off, only a click, a drop or a shortcut does.
    public var notchHoverOpens = true
    /// Opens Rick to type from any app, or closes it when it is open and has the keyboard. Nil until the person records one.
    public var summonShortcut: HotKeySetting?
    /// Which browser `browse` opens: Rick's own, a Chrome window Rick starts, or the person's own browser through its extension.
    public var browserEngine = BrowserEngine.webKit
    /// Lets the chat browser start from a copy of the user's browser logins. Off until the user agrees; turning it off deletes the copy.
    public var browserUseRealProfile = false
    /// Browsers by name whose logins may be copied. Nil means the one Rick would use by default, as before this was a choice.
    public var browserConsent: [String]?
    /// Browsers by extension key (`chrome`, `edge`, `brave`) whose own window Rick may drive through its extension.
    public var browserExtension: [String] = []
    /// The one model Rick answers with: `apple`, `pcc`, or `provider:model` such as `anthropic:claude-sonnet-5-5`. Nil until the person picks one, and nothing picks or replaces it for them.
    public var model: String?
    /// Providers the user agreed may receive their messages, files and screenshots. Sending to a provider needs its entry here.
    public var cloudConsent: [String] = []
    /// The most background tasks, crew helpers and watch runs working at once, clamped to 1...32. The rest wait for a slot.
    public var fanOutLimit = 4
    /// Wall time a long job may use in all, in minutes, clamped to 1...1440, unless its start names another.
    public var longJobMinutes = 30
    /// Input plus output tokens one chat turn may use on a model billed per token, clamped to `TokenAllowance.range`. Continue allows one more turn.
    public var turnUsageLimit = TokenAllowance.turnDefault
    /// The same across every turn of one local day.
    public var dailyUsageLimit = TokenAllowance.dayDefault
    /// One run of a watch, a background task or a phone message, which nobody watches and nothing continues by itself.
    public var unattendedUsageLimit = TokenAllowance.unattendedDefault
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
    /// Rick waits a few seconds before an outward action the person already allowed, such as a send, and shows a Cancel. Chat only; tasks and watches have no one to cancel.
    public var cancelWindow = true
    /// Every chat turn carries a line naming the front app, its window, its selected text and a browser's page address, and a spoken turn may carry a screenshot of that window.
    /// Off on a new install until the person allows it in setup or Settings.
    public var frontContext = false
    /// File search also finds words inside documents.
    public var searchInsideFiles = true
    /// Rick says what a long task is doing while it works.
    public var spokenProgress = true
    /// A finished background task's result is read aloud.
    public var speakTaskResults = true
    /// A background task that ends, fails or needs you posts a notification while the notch is closed.
    public var notifyTaskUpdates = true
    /// A suggestion Rick shows on its own is also read aloud.
    public var speakProactive = true
    /// Soft system sounds and trackpad taps when listening starts and ends, a task finishes or something needs your approval.
    public var soundEffects = true
    /// First-run setup has been finished or closed, so it does not open again by itself.
    public var onboardingCompleted = false
    /// The person's answer about the `rick` command: a link in ~/.local/bin and one marked PATH line in their login profile. Nil until they answer, and nothing is installed before then.
    public var commandLineTool: Bool?
    /// Audit rows older than this many days are dropped, clamped to 1...3650.
    public var auditRetentionDays = 90
    /// Undo entries and their saved file copies older than this many days are dropped, clamped to 1...3650.
    public var undoRetentionDays = 30
    /// After a reply, Rick may offer to remember a lasting fact you stated about yourself. Each one asks first.
    public var memorySuggestions = true
    /// Rick saves low-stakes facts you state about yourself without asking, and keeps lessons from your corrections. Health, money, legal, home location and other people's private details still ask. Each one can be undone.
    public var learnAutomatically = true
    /// Rick takes work from the owner's iPhone through iCloud. Only the person turns it on, in Settings.
    public var phoneEnabled = false
    /// Rick Keeper holds this Mac awake so your iPhone keeps getting answers, on power and on battery. It lets go on low charge, heat, Low Power Mode or a time limit.
    public var stayReachable = true
    /// With `stayReachable`, the awake hold also survives a closed lid. Needs the admin helper, which the person approves.
    public var lidAwake = true
    /// Rick Keeper holds this Mac awake with no time limit on power, lid closed included, and brings Rick back if it quits. On battery the usual low charge and closed lid limits apply. Needs the admin helper for a closed lid.
    public var alwaysOn = false
    /// When Sentinel asks before a request leaves for a domain you have not allowed.
    public var sentinelMode = SentinelMode.background
    /// Domains, and their subdomains, that Sentinel lets through without asking.
    public var sentinelAllow: [String] = []
    /// Domains, and their subdomains, that Sentinel always refuses.
    public var sentinelBlock: [String] = []
    /// How far a shell command's reach is cut down by the operating system. Unattended runs always use `strict`.
    public var shellSandbox = ShellSandboxMode.standard
    /// Rick's unprompted nudges, briefs and quiet hours.
    public var proactive = ProactiveSettings()
    /// Personal sources Rick learns from, all off until chosen.
    public var sources = SourcesSettings()
    /// The model for background work and memory learning: empty for the chat model, `apple` for the on-device model, else `provider:model`.
    public var backgroundModel = ""
    /// Monthly spending limit in US dollars, clamped to `spendCapRange`; 0 means none. Background work stops at 80 percent of it, chat at 100.
    public var spendMonthlyCap = 0.0
    public static let spendCapRange = 0.0...100_000
    /// Rick may drive the owner's own logged-in Safari, in tabs it opened itself. Off until the person connects it.
    public var safariConnector = false
    /// What the owner's iPhone may do, what reaches it, and when the owner counts as away.
    public var phone = PhoneSettings()
    /// Keys this version does not know, as JSON fragments, so a hand-added key survives a rewrite.
    private var unknown: [String: Data] = [:]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case customInstructions, disabledSkills, alwaysAllow, approvalMode, voiceEnabled, voiceKey, voiceTapToType, voiceDictionary, autoOpenOnAnswer, browserEngine, browserUseRealProfile, browserConsent, browserExtension, model, cloudConsent, reasoningEffort, imageOutput, imageOutputModels, scriptsMayAnswerApprovals, appControl, cancelWindow, frontContext, searchInsideFiles, spokenProgress, speakTaskResults, notifyTaskUpdates, speakProactive, soundEffects, onboardingCompleted, auditRetentionDays, undoRetentionDays, memorySuggestions, phoneEnabled, stayReachable, lidAwake, alwaysOn
        case sentinelMode, sentinelAllow, sentinelBlock, shellSandbox
        case learnAutomatically
        case fanOutLimit, longJobMinutes
        case turnUsageLimit, dailyUsageLimit, unattendedUsageLimit
        case notchDisplays, notchHoverOpens, summonShortcut
        case commandLineTool
    case proactive
        case sources
        case backgroundModel, spendMonthlyCap, safariConnector, phone
        /// Spelled the way `convertFromSnakeCase` reads `cloud_base_urls`, which would not match `URLs`.
        case cloudBaseURLs = "cloudBaseUrls"
    }
    /// The top-level keys of `settings.json`, snake_case, for a check that every one has a row in `SettingsSchema`.
    public static var keyNames: [String] { CodingKeys.allCases.map { IgnoredKeys.snakeCased($0.rawValue) } }

    public init() {}

    /// Every property starts at its default, so a key that is missing, null or of the wrong type leaves only that property alone.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&customInstructions, .customInstructions)
        try c.fill(&disabledSkills, .disabledSkills)
        try c.fill(&alwaysAllow, .alwaysAllow)
        c.fillRaw(&approvalMode, .approvalMode)
        try c.fill(&voiceEnabled, .voiceEnabled)
        try c.fill(&voiceKey, .voiceKey)
        try c.fill(&voiceTapToType, .voiceTapToType)
        try c.fill(&voiceDictionary, .voiceDictionary)
        voiceDictionary = Array(voiceDictionary.prefix(Self.maxVoiceDictionaryWords))
        try c.fill(&autoOpenOnAnswer, .autoOpenOnAnswer)
        c.fillRaw(&notchDisplays, .notchDisplays)
        try c.fill(&notchHoverOpens, .notchHoverOpens)
        try c.fill(&summonShortcut, .summonShortcut)
        c.fillRaw(&browserEngine, .browserEngine)
        try c.fill(&browserUseRealProfile, .browserUseRealProfile)
        try c.fill(&browserConsent, .browserConsent)
        try c.fill(&browserExtension, .browserExtension)
        try c.fill(&model, .model)
        try c.fill(&cloudConsent, .cloudConsent)
        try c.fill(&fanOutLimit, .fanOutLimit)
        fanOutLimit = min(max(fanOutLimit, 1), 32)
        try c.fill(&longJobMinutes, .longJobMinutes)
        longJobMinutes = min(max(longJobMinutes, 1), 1440)
        let usage = TokenAllowance.range
        try c.fill(&turnUsageLimit, .turnUsageLimit)
        turnUsageLimit = min(max(turnUsageLimit, usage.lowerBound), usage.upperBound)
        try c.fill(&dailyUsageLimit, .dailyUsageLimit)
        dailyUsageLimit = min(max(dailyUsageLimit, usage.lowerBound), usage.upperBound)
        try c.fill(&unattendedUsageLimit, .unattendedUsageLimit)
        unattendedUsageLimit = min(max(unattendedUsageLimit, usage.lowerBound), usage.upperBound)
        try c.fill(&cloudBaseURLs, .cloudBaseURLs)
        try c.fill(&reasoningEffort, .reasoningEffort)
        try c.fill(&imageOutput, .imageOutput)
        try c.fill(&imageOutputModels, .imageOutputModels)
        try c.fill(&scriptsMayAnswerApprovals, .scriptsMayAnswerApprovals)
        try c.fill(&appControl, .appControl)
        try c.fill(&cancelWindow, .cancelWindow)
        try c.fill(&frontContext, .frontContext)
        try c.fill(&searchInsideFiles, .searchInsideFiles)
        try c.fill(&spokenProgress, .spokenProgress)
        try c.fill(&speakTaskResults, .speakTaskResults)
        try c.fill(&notifyTaskUpdates, .notifyTaskUpdates)
        try c.fill(&speakProactive, .speakProactive)
        try c.fill(&soundEffects, .soundEffects)
        try c.fill(&onboardingCompleted, .onboardingCompleted)
        try c.fill(&commandLineTool, .commandLineTool)
        try c.fill(&auditRetentionDays, .auditRetentionDays)
        auditRetentionDays = min(max(auditRetentionDays, 1), 3650)
        try c.fill(&undoRetentionDays, .undoRetentionDays)
        undoRetentionDays = min(max(undoRetentionDays, 1), 3650)
        try c.fill(&memorySuggestions, .memorySuggestions)
        try c.fill(&learnAutomatically, .learnAutomatically)
        c.fillRaw(&sentinelMode, .sentinelMode)
        try c.fill(&sentinelAllow, .sentinelAllow)
        try c.fill(&sentinelBlock, .sentinelBlock)
        c.fillRaw(&shellSandbox, .shellSandbox)
        try c.fill(&proactive, .proactive)
        try c.fill(&sources, .sources)
        try c.fill(&phoneEnabled, .phoneEnabled)
        try c.fill(&stayReachable, .stayReachable)
        try c.fill(&lidAwake, .lidAwake)
        try c.fill(&alwaysOn, .alwaysOn)
        try c.fill(&backgroundModel, .backgroundModel)
        try c.fill(&spendMonthlyCap, .spendMonthlyCap)
        spendMonthlyCap = min(max(spendMonthlyCap, Self.spendCapRange.lowerBound), Self.spendCapRange.upperBound)
        try c.fill(&safariConnector, .safariConnector)
        try c.fill(&phone, .phone)
    }

    public static func decode(_ data: Data) throws -> RickSettings {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var settings = try IgnoredKeys.$current.withValue(IgnoredKeys.current ?? IgnoredKeys()) { try decoder.decode(RickSettings.self, from: data) }
        let known = Set(CodingKeys.allCases.map(\.rawValue))
        for (key, value) in (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] where !known.contains(camelCased(key)) && !retired.contains(camelCased(key)) {
            settings.unknown[key] = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        }
        return settings
    }

    /// Keys of features that are gone. They are not kept as unknown, so the next write of the file drops them; the file is never rewritten just for this.
    private static let retired: Set<String> = ["wakeWord", "meetingsEnabled", "meetingsRetentionDays", "curtainMode", "telegramEnabled", "cursorCompanion", "sessionGapMinutes", "dayStartHour", "sensitiveApps", "dictation"]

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
final class IgnoredKeys: Sendable {
    @TaskLocal static var current: IgnoredKeys?
    private let found = OSAllocatedUnfairLock<[String]>(initialState: [])
    var paths: [String] { found.withLock { $0 } }

    func note(_ path: [any CodingKey], _ key: any CodingKey) {
        let name = (path + [key]).map { Self.snakeCased($0.stringValue) }.joined(separator: ".")
        found.withLock { if !$0.contains(name) { $0.append(name) } }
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
