import Foundation

/// When the awake hold keeps holding. Pure: the caller supplies the clock and the power state.
public enum HoldPolicy {
    /// Release at or below this charge while on battery.
    public static let floor = 20
    /// A hold dropped for the floor comes back only at `floor + hysteresis`, so a charge hovering at the line does not flap.
    public static let hysteresis = 5
    public static let maxHold: TimeInterval = 8 * 3600

    public enum Release: String, Codable, Sendable, Equatable { case battery, lowPower, timer, off }
    public enum Decision: Equatable, Sendable { case hold, release(Release) }

    /// `armedAt` nil means the hold is off. `holding` is what the last decision was, which only the battery floor reads.
    /// The timer needs no memory: `armedAt` stays put until the person arms again, so it stays expired.
    public static func decide(_ snapshot: PowerSnapshot, armedAt: Date?, now: Date, holding: Bool = true) -> Decision {
        guard let armedAt else { return .release(.off) }
        if now.timeIntervalSince(armedAt) >= maxHold { return .release(.timer) }
        if snapshot.lowPower { return .release(.lowPower) }
        if snapshot.onBattery, let percent = snapshot.percent, percent <= (holding ? floor : floor + hysteresis - 1) { return .release(.battery) }
        return .hold
    }
}
