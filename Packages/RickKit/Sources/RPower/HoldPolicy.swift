import Foundation

/// When the awake hold keeps holding. Pure: the caller supplies the clock and the power state.
public enum HoldPolicy {
    /// Release at or below this charge while on battery.
    public static let floor = 30
    /// A hold dropped for the floor comes back only at `floor + hysteresis`, so a charge hovering at the line does not flap.
    public static let hysteresis = 5
    public static let maxHold: TimeInterval = 8 * 3600
    /// On battery the hold gives up sooner, counted from when it began running on battery.
    public static let batteryMaxHold: TimeInterval = 2 * 3600

    public enum Release: String, Codable, Sendable, Equatable { case battery, lowPower, thermal, timer, off }
    public enum Decision: Equatable, Sendable { case hold, release(Release) }

    /// `armedAt` nil means the hold is off. `holding` is what the last decision was, which only the battery floor reads.
    /// The `maxHold` timer needs no memory: `armedAt` stays put until the person arms again, so it stays expired. `batterySince` is when the hold began drawing on battery; plugging in clears it, so a battery timeout recovers on power.
    public static func decide(_ snapshot: PowerSnapshot, armedAt: Date?, now: Date, holding: Bool = true, batterySince: Date? = nil) -> Decision {
        guard let armedAt else { return .release(.off) }
        if now.timeIntervalSince(armedAt) >= maxHold { return .release(.timer) }
        if snapshot.onBattery, let batterySince, now.timeIntervalSince(batterySince) >= batteryMaxHold { return .release(.timer) }
        if snapshot.lowPower { return .release(.lowPower) }
        if snapshot.thermalHot { return .release(.thermal) }
        if snapshot.onBattery, let percent = snapshot.percent, percent <= (holding ? floor : floor + hysteresis - 1) { return .release(.battery) }
        return .hold
    }
}
