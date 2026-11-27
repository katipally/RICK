import Foundation

/// The two sides of the root helper that keeps a closed lid awake, as NSXPC speaks it.
@objc public protocol LidHelperProtocol {
    /// Turns lid-closed awake on or off. The helper drops it by itself after `leaseSeconds` unless asked again.
    func setLidAwake(_ on: Bool, leaseSeconds: Int, reply: @escaping (Bool, String?) -> Void)
    /// Whether lid-closed awake is on, and when its lease ends.
    func status(reply: @escaping (Bool, Date?) -> Void)
}

/// What the root helper accepts and how it reads `pmset`. They live here, not in the helper's tool target, so tests can reach them.
public enum LidHelperRules {
    public static let longestLease = 300

    public static func acceptsLease(_ seconds: Int) -> Bool { (1...longestLease).contains(seconds) }

    /// `pmset -g` prints a `SleepDisabled` line with 1 or 0. No such line means sleep is not disabled.
    public static func sleepDisabled(pmsetOutput text: String) -> Bool {
        for line in text.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.first == "SleepDisabled" { return words.dropFirst().first == "1" }
        }
        return false
    }
}

public enum PowerIdentity {
    public static let lidHelperService = "com.katipally.rick.lidhelper"
    public static let keeperBundleID = "com.katipally.rick.keeper"
    public static let lidHelperBundleID = "com.katipally.rick.lidhelper"
    public static let appBundleID = "com.katipally.rick"
}
