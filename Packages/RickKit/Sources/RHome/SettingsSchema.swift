import Foundation

/// A setting's value as the `settings` tool reads and writes it.
public enum SettingValue: Sendable, Equatable {
    case bool(Bool), int(Int), text(String), list([String]), map([String: String])

    public var display: String {
        switch self {
        case .bool(let on): on ? "on" : "off"
        case .int(let number): String(number)
        case .text(let text): text.isEmpty ? "(empty)" : text.redactingURLSecrets
        case .list(let items): items.isEmpty ? "(none)" : items.map(\.redactingURLSecrets).joined(separator: ", ")
        case .map(let pairs): pairs.isEmpty ? "(none)" : pairs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.redactingURLSecrets)" }.joined(separator: ", ")
        }
    }

    var json: Any {
        switch self {
        case .bool(let on): on
        case .int(let number): number
        case .text(let text): text
        case .list(let items): items
        case .map(let pairs): pairs
        }
    }
}

extension String {
    /// The text with what a URL can carry as a secret taken out: its user name and password, its query and its fragment. `https://me:pw@host/p?token=x` reads `https://…@host/p?…`.
    /// This is the one place a setting's value is made fit for the model, so no key needs its own rule. O(length).
    var redactingURLSecrets: String {
        replacing(#/([A-Za-z][A-Za-z0-9+.\-]*://)(?:[^\s/?#]*(@))?([^\s/?#]*)([^\s?#]*)(\?[^\s#]*)?(#\S*)?/#) { match in
            match.1 + (match.2 == nil ? "" : "…@") + match.3 + match.4 + (match.5 == nil ? "" : "?…") + (match.6 == nil ? "" : "#…")
        }
    }
}

/// Why a value was refused, in words for the model.
public struct SettingProblem: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
}

/// One key of `settings.json`: what it holds, who may change it, and how a change reaches the running app.
public struct SettingSpec: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case bool, int(ClosedRange<Int>), text(maxLength: Int), choice([String]), list(maxCount: Int)
        /// A table of text to text, written as a JSON object.
        case map
        /// A shape this tool does not edit.
        case object
    }

    public enum Gate: Sendable, Equatable {
        /// Applies at once and can be undone.
        case free
        /// Switching it on asks; switching it off applies at once.
        case confirmOn
        /// Every change asks.
        case confirm
        /// Governs what Rick may do or where data goes. Only the person changes it, in Settings.
        case locked
        /// Edited through another tool, named here.
        case tool(String)
    }

    /// How a write reaches the running app. `plain` is a file write followed by the hook every settings change runs; the others go through the setter that checks or applies more.
    public enum Route: Sendable, Equatable { case plain, voice, model }

    /// The snake_case path as `settings.json` spells it, `proactive.quiet_hours` for a nested one.
    public let key: String
    public let kind: Kind
    public let doc: String
    public let gate: Gate
    public let route: Route

    public init(_ key: String, _ kind: Kind, _ doc: String, gate: Gate = .free, route: Route = .plain) {
        self.key = key; self.kind = kind; self.doc = doc; self.gate = gate; self.route = route
    }

    /// Whether setting `value` needs the person's answer first.
    public func confirms(_ value: SettingValue) -> Bool {
        switch gate {
        case .confirm: true
        case .confirmOn: value == .bool(true)
        case .free, .locked, .tool: false
        }
    }

    public func read(from settings: RickSettings) -> SettingValue? {
        guard let json = settings.json(at: key) else { return nil }
        switch kind {
        case .bool: return (json as? NSNumber).map { .bool($0.boolValue) }
        case .int: return (json as? NSNumber).map { .int($0.intValue) }
        case .text, .choice: return (json as? String).map(SettingValue.text)
        case .list: return (json as? [String]).map(SettingValue.list)
        case .map: return (json as? [String: String]).map(SettingValue.map)
        case .object: return nil
        }
    }

    /// `settings` with this key set. The decode clamps and drops what it does not know, so a value `parse` let through lands as given.
    public func write(_ value: SettingValue, into settings: RickSettings) throws -> RickSettings {
        var object = try settings.jsonObject()
        Self.assign(value.json, at: key.split(separator: ".").map(String.init)[...], in: &object)
        return try RickSettings.decode(JSONSerialization.data(withJSONObject: object))
    }

    private static func assign(_ value: Any, at path: ArraySlice<String>, in object: inout [String: Any]) {
        guard let head = path.first else { return }
        if path.count == 1 { object[head] = value; return }
        var child = object[head] as? [String: Any] ?? [:]
        assign(value, at: path.dropFirst(), in: &child)
        object[head] = child
    }

    /// The value `text` means for this key, or the reason it is refused.
    public func parse(_ text: String) throws -> SettingValue {
        guard text.utf8.count <= SettingsSchema.inputLimit else { throw SettingProblem(message: "\(key) takes at most \(SettingsSchema.inputLimit / 1024) KB of text.") }
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .bool:
            switch word.lowercased() {
            case "true", "on", "yes", "1", "enable", "enabled": return .bool(true)
            case "false", "off", "no", "0", "disable", "disabled": return .bool(false)
            default: throw SettingProblem(message: "\(key) takes on or off.")
            }
        case .int(let range):
            guard let number = Int(word), range.contains(number) else { throw SettingProblem(message: "\(key) takes a whole number from \(range.lowerBound) to \(range.upperBound).") }
            return .int(number)
        case .text(let limit):
            guard word.count <= limit, word.utf8.count <= limit * 4 else { throw SettingProblem(message: "\(key) takes at most \(limit) characters.") }
            return .text(word)
        case .choice(let choices):
            guard let match = choices.first(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { throw SettingProblem(message: "\(key) takes one of: \(choices.joined(separator: ", ")).") }
            return .text(match)
        case .list(let limit):
            if word.hasPrefix("["), (try? JSONSerialization.jsonObject(with: Data(word.utf8))) as? [String] == nil { throw SettingProblem(message: "\(key) takes comma separated items or a JSON array of text.") }
            let items = Self.items(of: word)
            guard items.count <= limit else { throw SettingProblem(message: "\(key) takes at most \(limit) items.") }
            guard items.allSatisfy({ $0.utf8.count <= SettingsSchema.textLimit * 4 }) else { throw SettingProblem(message: "Each item of \(key) takes at most \(SettingsSchema.textLimit) characters.") }
            return .list(items)
        case .map:
            guard let data = word.data(using: .utf8), let pairs = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { throw SettingProblem(message: "\(key) takes a JSON object of text values.") }
            return .map(pairs)
        case .object:
            throw SettingProblem(message: "\(key) cannot be edited here.")
        }
    }

    /// A JSON array of strings, or comma separated words; empty items go and a repeat is kept once.
    private static func items(of text: String) -> [String] {
        let raw = text.hasPrefix("[") ? (text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String] } ?? []) : text.split(separator: ",").map(String.init)
        var seen = Set<String>()
        return raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// Every setting the `settings` tool knows. A test fails when a key of `RickSettings` has no row here, so a new setting has to say who may change it.
public enum SettingsSchema {
    /// Characters of free text a chat may write into a setting.
    static let textLimit = 2_000
    /// Bytes of text one value may arrive as, whatever its kind, so a pasted file is refused before it is parsed.
    static let inputLimit = 64 * 1024

    public static let all: [SettingSpec] = [
        SettingSpec("custom_instructions", .text(maxLength: textLimit), "Standing instructions added to every chat.", gate: .confirm),
        SettingSpec("disabled_skills", .list(maxCount: 200), "Skills switched off.", gate: .tool("connections")),
        SettingSpec("always_allow", .list(maxCount: 500), "Actions never asked about again.", gate: .locked),
        SettingSpec("approval_mode", .choice(["askOnce", "auto"]), "Whether approvals are asked or skipped.", gate: .locked),
        SettingSpec("voice_enabled", .bool, "Hold-to-talk voice.", route: .voice),
        SettingSpec("voice_key", .text(maxLength: 16), "Push-to-talk key: option, rightOption, control or fn.", route: .voice),
        SettingSpec("voice_tap_to_type", .bool, "A tap of the talk key opens the notch to type."),
        SettingSpec("voice_dictionary", .list(maxCount: RickSettings.maxVoiceDictionaryWords), "Names and terms the speech engine gets wrong."),
        SettingSpec("auto_open_on_answer", .bool, "A closed notch opens itself when an answer or approval needs to be seen."),
        SettingSpec("notch_displays", .choice(["all", "notchOrMain", "active"]), "Displays that show a notch: all, the notched or main one, or the one with the front window."),
        SettingSpec("notch_hover_opens", .bool, "Resting the pointer on a closed notch opens it."),
        SettingSpec("summon_shortcut", .object, "The global shortcut that opens Rick to type. Recorded in Settings.", gate: .locked),
        SettingSpec("browser_engine", .choice(["webkit", "chrome", "own"]), "Which browser the chat browser uses: Rick's own, a Chrome window, or your own browser through its extension.", gate: .locked),
        SettingSpec("browser_use_real_profile", .bool, "The chat browser may start from a copy of your browser logins.", gate: .confirmOn),
        SettingSpec("browser_consent", .list(maxCount: 20), "Browsers whose logins may be copied.", gate: .locked),
        SettingSpec("browser_extension", .list(maxCount: 20), "Browsers Rick may drive through its extension.", gate: .locked),
        SettingSpec("model", .text(maxLength: 200), "The one model Rick answers with: apple, pcc or provider:model.", gate: .tool("models"), route: .model),
        SettingSpec("cloud_consent", .list(maxCount: 20), "Providers allowed to receive your data.", gate: .locked),
        SettingSpec("fan_out_limit", .int(1...32), "Most background tasks and crew helpers working at once."),
        SettingSpec("long_job_minutes", .int(1...1_440), "Wall time a long job may use, in minutes."),
        // A spend ceiling the model could raise for itself would bound nothing, so only the person changes these.
        SettingSpec("turn_usage_limit", .int(TokenAllowance.range), "Input plus output tokens one chat turn may use.", gate: .locked),
        SettingSpec("daily_usage_limit", .int(TokenAllowance.range), "Input plus output tokens all turns may use in one local day.", gate: .locked),
        SettingSpec("unattended_usage_limit", .int(TokenAllowance.range), "Tokens one watch, background task or phone message run may use.", gate: .locked),
        SettingSpec("spend_monthly_cap", .int(Int(RickSettings.spendCapRange.lowerBound)...Int(RickSettings.spendCapRange.upperBound)), "Monthly spending limit in US dollars; 0 means none. Background work stops at 80 percent of it.", gate: .locked),
        // Background work and memory learning send what they read to this model, so only the person picks it.
        SettingSpec("background_model", .text(maxLength: 200), "The model for background work and memory: empty for the chat model, apple for on-device, or provider:model.", gate: .locked),
        SettingSpec("cloud_base_urls", .map, "Server address per cloud provider.", gate: .locked),
        SettingSpec("reasoning_effort", .map, "Thinking level per provider.", gate: .tool("models")),
        SettingSpec("image_output", .choice(["off", "openai", "google", "openrouter", "apple"]), "Where pictures are made; the prompt goes to that provider.", gate: .confirm),
        SettingSpec("image_output_models", .map, "Image model per image provider."),
        SettingSpec("phone_enabled", .bool, "Rick takes work from your iPhone through iCloud.", gate: .locked),
        SettingSpec("stay_reachable", .bool, "Rick Keeper keeps this Mac awake so your iPhone keeps getting answers.", gate: .locked),
        SettingSpec("lid_awake", .bool, "The awake hold also survives a closed lid.", gate: .locked),
        SettingSpec("always_on", .bool, "This Mac stays awake, lid closed included, and Rick comes back if it quits, so routines, goals and iPhone tasks keep running.", gate: .locked),
        SettingSpec("phone.can_view", .bool, "Your iPhone may watch this Mac's screen.", gate: .locked),
        SettingSpec("phone.can_control", .bool, "Your iPhone may take control of this Mac.", gate: .locked),
        SettingSpec("phone.can_approve", .bool, "Your iPhone may answer approval cards.", gate: .locked),
        SettingSpec("phone.send_questions", .bool, "Questions Rick asks go to your iPhone."),
        SettingSpec("phone.send_approvals", .bool, "Approval cards go to your iPhone."),
        SettingSpec("phone.send_suggestions", .bool, "Suggestions go to your iPhone."),
        SettingSpec("phone.suggestions_per_day", .int(PhoneSettings.suggestionsPerDayRange), "Most suggestions sent to your iPhone in one day."),
        SettingSpec("phone.send_summaries", .bool, "A finished task's summary goes to your iPhone."),
        SettingSpec("phone.away_when_locked", .bool, "You count as away while this Mac is locked."),
        SettingSpec("phone.away_idle_minutes", .int(PhoneSettings.awayIdleMinutesRange), "You count as away after this many idle minutes; 0 turns it off."),
        SettingSpec("scripts_may_answer_approvals", .bool, "Programs may answer approval cards.", gate: .locked),
        SettingSpec("app_control", .bool, "Rick may operate apps for you.", gate: .locked),
        SettingSpec("safari_connector", .bool, "Rick may drive your own logged-in Safari, in tabs it opened itself.", gate: .locked),
        SettingSpec("cancel_window", .bool, "Rick waits a few seconds, with a Cancel, before an allowed outward action.", gate: .confirm),
        SettingSpec("front_context", .bool, "Chat turns carry the front app, window and selected text.", gate: .confirmOn),
        SettingSpec("search_inside_files", .bool, "File search also finds words inside documents."),
        SettingSpec("spoken_progress", .bool, "Rick says what a long task is doing."),
        SettingSpec("speak_task_results", .bool, "A finished background task's result is read aloud."),
        SettingSpec("notify_task_updates", .bool, "A task that ends, fails or needs you posts a notification."),
        SettingSpec("speak_proactive", .bool, "A suggestion Rick shows on its own is also read aloud."),
        SettingSpec("sound_effects", .bool, "Soft sounds and haptics when listening starts and ends, a task finishes or Rick needs your approval."),
        SettingSpec("onboarding_completed", .bool, "First-run setup is done.", gate: .locked),
        // It edits the person's shell profile, so only they change it, in setup or Settings.
        SettingSpec("command_line_tool", .bool, "The rick command is linked into ~/.local/bin, with one marked PATH line in ~/.zprofile.", gate: .locked),
        SettingSpec("audit_retention_days", .int(1...3_650), "Audit rows older than this many days are dropped.", gate: .confirm),
        SettingSpec("undo_retention_days", .int(1...3_650), "Undo entries older than this many days are dropped.", gate: .confirm),
        SettingSpec("memory_suggestions", .bool, "After a reply Rick may offer to remember a fact about you."),
        SettingSpec("learn_automatically", .bool, "Rick saves low-stakes facts you state without asking.", gate: .confirmOn),
        SettingSpec("sentinel_mode", .choice(["background", "all", "off"]), "When Sentinel asks before a request leaves for a new domain.", gate: .locked),
        SettingSpec("sentinel_allow", .list(maxCount: 500), "Domains Sentinel lets through.", gate: .locked),
        SettingSpec("sentinel_block", .list(maxCount: 500), "Domains Sentinel always refuses.", gate: .locked),
        SettingSpec("shell_sandbox", .choice(["standard", "strict", "off"]), "How far the operating system limits what a shell command can read, write and reach.", gate: .locked),
        SettingSpec("proactive.enabled", .bool, "Master switch for Rick's unprompted nudges and briefs."),
        SettingSpec("proactive.volume", .choice(["off", "low", "normal", "high"]), "How much Rick may speak up."),
        SettingSpec("proactive.reminders", .bool, "Offer reminders."),
        SettingSpec("proactive.promises", .bool, "Offer to track promises you made."),
        SettingSpec("proactive.follow_ups", .bool, "Offer follow-ups."),
        SettingSpec("proactive.side_chats", .bool, "Offer side chats."),
        SettingSpec("proactive.watching", .bool, "Tell you about updates from what you asked Rick to watch."),
        SettingSpec("proactive.attention", .bool, "Nudge about replies you owe and meetings to prepare for, from Mail, Messages and Calendar."),
        SettingSpec("proactive.quiet_hours", .bool, "Stay quiet between the quiet start and end."),
        SettingSpec("proactive.quiet_start_minute", .int(0...1_439), "Quiet hours start, minutes after midnight."),
        SettingSpec("proactive.quiet_end_minute", .int(0...1_439), "Quiet hours end, minutes after midnight."),
        SettingSpec("proactive.respect_focus", .bool, "Stay quiet while a macOS Focus is on."),
        SettingSpec("sources.enabled", .list(maxCount: 20), "Personal sources that are on.", gate: .tool("connections")),
        SettingSpec("sources.graph", .bool, "Link up people, places and topics from the sources that are on.", gate: .confirmOn),
        SettingSpec("sources.writing_style", .bool, "Learn how you write from your sent Messages and Mail, for drafts.", gate: .confirmOn),
        SettingSpec("sources.retention_days", .int(7...730), "Source rows not seen for this many days are dropped.", gate: .confirm),
        SettingSpec("sources.cloud", .map, "What a model off this Mac may read, per source.", gate: .locked)
    ]

    public static let byKey: [String: SettingSpec] = Dictionary(all.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })

    /// Names a person would not want a chat to read or write, whatever the file holds.
    private static let secretWords = ["secret", "password", "passwd", "token", "api_key", "apikey", "credential", "keychain"]
    public static func looksSecret(_ key: String) -> Bool { secretWords.contains { key.lowercased().contains($0) } }

    /// The specs whose key or doc holds every word of `query`, in table order; all of them for an empty query. O(specs x words).
    public static func search(_ query: String) -> [SettingSpec] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return all.filter { spec in
            guard !looksSecret(spec.key) else { return false }
            let text = (spec.key.replacingOccurrences(of: "_", with: " ") + " " + spec.doc).lowercased()
            return words.allSatisfy(text.contains)
        }
    }
}

extension RickSettings {
    func jsonObject() throws -> [String: Any] { try JSONSerialization.jsonObject(with: encoded()) as? [String: Any] ?? [:] }

    func json(at key: String) -> Any? {
        key.split(separator: ".").reduce(Optional<Any>.some((try? jsonObject()) ?? [:])) { ($0 as? [String: Any])?[String($1)] }
    }
}
