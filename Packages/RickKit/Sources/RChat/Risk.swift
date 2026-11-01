import Foundation

/// What an action can do to the user's world. These are classes of risk, not autonomy levels: the policy below them is fixed.
public enum Risk: String, Codable, Sendable, CaseIterable {
    /// Looks only.
    case read
    /// A change Rick can undo from its journal.
    case reversibleWrite
    /// Reaches other people or services: send, post, buy, publish, submit.
    case externalEffect
    /// Deletes or overwrites something the journal cannot give back.
    case destructive
    /// Settings, login items, permissions, startup files, shell, installs, control of another app.
    case system

    /// Only an undoable change may be remembered, and only for the exact action and site it was approved for.
    public var canRemember: Bool { self == .reversibleWrite }
    /// Needs a deliberate answer: a new card waits out the arming delay and is never auto-allowed.
    public var isHighStakes: Bool { self != .read && self != .reversibleWrite }
    /// A crash during this action must never trigger a rerun.
    public var isOutward: Bool { self != .read }
}

/// Where an answer came from. A phone carries its device after the colon, for example `phone:ab12`.
public struct Surface: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let notch = Surface(rawValue: "notch")
    public static let cli = Surface(rawValue: "cli")
    public static let voice = Surface(rawValue: "voice")
    public static let policy = Surface(rawValue: "policy")
    public static let timeout = Surface(rawValue: "timeout")
    public static func phone(_ device: String) -> Surface { Surface(rawValue: "phone:" + device) }
}

/// Commands no approval can unlock. They are checked before any policy or prompt.
enum Hardline {
    private static let tools: Set<String> = ["shell", "computer", "mcp"]
    private static let patterns: [(reason: String, regex: NSRegularExpression)] = [
        ("deleting the whole disk or home folder", #"\brm\s+(?:-[a-zA-Z]*\s+)*(?:/|~|\$HOME|/\*|~/\*)(?:\s|$)"#),
        ("running as root", #"(?:^|[\s;&|(])sudo\b"#),
        ("erasing or formatting a disk", #"\b(?:mkfs(?:\.\w+)?|newfs\w*|diskutil\s+(?:erase|partition|zero|secure))"#),
        ("writing to a raw disk", #"\bdd\b[^\n]*\bof=/dev/(?:r?disk|sd)"#),
        ("a fork bomb", #":\(\)\s*\{\s*:\s*\|\s*:"#),
        ("piping a download into a shell", #"\b(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b"#),
        ("changing system integrity protection", #"\bcsrutil\b"#),
        ("reading keychain secrets", #"\bsecurity\s+(?:dump-keychain|find-(?:generic|internet)-password\b[^\n]*\s-[a-z]*[wg])"#),
        ("recursively opening up permissions on the root", #"\bch(?:mod|own)\s+-R\s+[^\n]*\s/(?:\s|$)"#)
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1, options: [.caseInsensitive])) }

    /// Why this request is out of bounds, or nil. Only tools that run arbitrary commands are scanned.
    static func violation(tool: String, text: String) -> String? {
        guard tools.contains(tool) else { return nil }
        let whole = NSRange(text.startIndex..., in: text)
        return patterns.first { $0.regex.firstMatch(in: text, range: whole) != nil }?.reason
    }
}
