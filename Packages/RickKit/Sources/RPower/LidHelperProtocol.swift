import Foundation

/// The two sides of the root helper that keeps a closed lid awake, as NSXPC speaks it.
@objc public protocol LidHelperProtocol {
    /// Turns lid-closed awake on or off. The helper drops it by itself after `leaseSeconds` unless asked again.
    func setLidAwake(_ on: Bool, leaseSeconds: Int, reply: @escaping (Bool, String?) -> Void)
    /// Whether lid-closed awake is on, and when its lease ends.
    func status(reply: @escaping (Bool, Date?) -> Void)
    /// Has the system wake the Mac at `at` for scheduled work that needs it, replacing the wake this helper set before. A nil `at` cancels it. Setting a wake takes root, which is why it is here and not in the app.
    func scheduleWake(_ at: Date?, reply: @escaping (Bool, String?) -> Void)
}

/// What the root helper accepts and how it reads `pmset`. They live here, not in the helper's tool target, so tests can reach them.
public enum LidHelperRules {
    public static let longestLease = 300
    /// The keeper's own one day ceiling plus a margin. A lease that lapsed past it is not taken back; one still renewed starts another day, because the keeper decides when to let go.
    public static let ceiling: TimeInterval = 86_400 + 900
    /// The helper's copy of the keeper's cutoffs: a stuck keeper still cannot hold a closed lid through heat, a low battery, or a long stretch on battery.
    public static let batteryFloor = 30, batteryCap: TimeInterval = 1_800
    /// The refusal when another app turned sleep back on under the helper, so the keeper can tell it from a helper that is missing.
    public static let conflict = "Another app turned sleep back on."

    public static func acceptsLease(_ seconds: Int) -> Bool { (1...longestLease).contains(seconds) }

    /// Why a closed lid may not be held awake now, or nil when it may. `onBatterySince` is when the arm began drawing on battery, nil on power.
    public static func refusal(_ power: PowerSnapshot, onBatterySince: Date?, now: Date = .now) -> String? {
        if power.thermal == .serious || power.thermal == .critical { return "The Mac is too hot to keep a closed lid awake." }
        guard power.onBattery else { return nil }
        if let percent = power.percent, percent <= batteryFloor { return "The battery is at \(batteryFloor)% or lower." }
        return now.timeIntervalSince(onBatterySince ?? now) >= batteryCap ? "A closed lid stays awake on battery for 30 minutes at most." : nil
    }

    /// A wake is accepted from a few seconds ahead to a week ahead, so a caller cannot leave a far-off or past event on the schedule.
    public static let farthestWake: TimeInterval = 7 * 86_400, nearestWake: TimeInterval = 5

    public static func acceptsWake(_ at: Date, now: Date = .now) -> Bool {
        (nearestWake...farthestWake).contains(at.timeIntervalSince(now))
    }

    /// The time as `pmset schedule` reads it: month/day/year hours:minutes:seconds in the Mac's own zone.
    public static func wakeStamp(_ at: Date, zone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "MM/dd/yy HH:mm:ss"
        return formatter.string(from: at)
    }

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
    public static let appBundleID = "com.katipally.rick"
    /// The owner `pmset` records on the wake the helper schedules; cancelling needs the same one.
    public static let wakeOwner = "Rick"
}
