import Foundation

/// System-wide dictation: hold a key, speak, and the text lands in the focused field of any app. Off until chosen.
public struct DictationSettings: Codable, Sendable, Equatable {
    public var enabled = false
    /// `PushToTalkKey` raw value. Empty until the person picks one, and nothing listens without it. Settings keeps it from matching the voice key; an unknown one counts as none.
    public var key = ""
    /// Apple's on-device model tidies punctuation, fillers and casing. Off by default; a slow or failed pass inserts the raw text.
    public var cleanup = false
    /// The cleanup also reads the front app and window title. Needs `cleanup`.
    public var screenAware = false
    /// Names and terms the speech engine gets wrong, spelled the way the person wants them.
    public var dictionary: [String] = []

    /// Spoken trigger phrases and the text they type, matched whole-word and case-insensitively.
    public var shortcuts: [DictationShortcut] = []
    /// Spoken "comma", "new line" and the like become symbols.
    public var spokenPunctuation = true

    public static let maxDictionaryWords = 100
    public static let maxShortcuts = 100
    public static let maxShortcutExpansion = 1000

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? key
        cleanup = try c.decodeIfPresent(Bool.self, forKey: .cleanup) ?? cleanup
        screenAware = try c.decodeIfPresent(Bool.self, forKey: .screenAware) ?? screenAware
        dictionary = Array((try c.decodeIfPresent([String].self, forKey: .dictionary) ?? []).prefix(Self.maxDictionaryWords))
        shortcuts = (try c.decodeIfPresent([DictationShortcut].self, forKey: .shortcuts) ?? []).prefix(Self.maxShortcuts).map {
            DictationShortcut(trigger: $0.trigger, expansion: String($0.expansion.prefix(Self.maxShortcutExpansion)))
        }
        spokenPunctuation = try c.decodeIfPresent(Bool.self, forKey: .spokenPunctuation) ?? spokenPunctuation
    }
}

public struct DictationShortcut: Codable, Sendable, Equatable {
    public var trigger: String
    /// Typed exactly as written.
    public var expansion: String

    public init(trigger: String, expansion: String) {
        self.trigger = trigger
        self.expansion = expansion
    }

    /// Only words can be matched in speech, so a trigger of anything else would never fire.
    public var hasSpeakableTrigger: Bool {
        let words = trigger.filter { !$0.isWhitespace }
        return !words.isEmpty && words.allSatisfy { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}" }
    }
}
