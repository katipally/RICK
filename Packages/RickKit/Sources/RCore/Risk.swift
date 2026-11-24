import Foundation

/// What an action can do to the user's world. These are classes of risk, not autonomy levels: the policy below them is fixed.
public enum Risk: String, Codable, Sendable, CaseIterable, Comparable {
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

    /// In declaration order, so `.read` is the least and `.system` the most.
    public static func < (a: Self, b: Self) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }

    /// Needs a deliberate answer: a new card waits out the arming delay and is never auto-allowed.
    public var isHighStakes: Bool { self != .read && self != .reversibleWrite }
    /// How long a new high-stakes card refuses Allow, on every surface, so a click aimed at something else cannot land on it.
    public static let armingDelay: Duration = .milliseconds(500)
    /// A crash during this action must never trigger a rerun.
    public var isOutward: Bool { self != .read }
}

/// Where an answer came from.
public struct Surface: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let notch = Surface(rawValue: "notch")
    public static let cli = Surface(rawValue: "cli")
    public static let voice = Surface(rawValue: "voice")
    public static let telegram = Surface(rawValue: "telegram")
    public static let policy = Surface(rawValue: "policy")
    public static let auto = Surface(rawValue: "auto")
    public static let timeout = Surface(rawValue: "timeout")
    public static let sessionPass = Surface(rawValue: "session pass")
}
