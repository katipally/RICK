import Foundation

/// Whether the keeper holds the Mac awake, and how. Pure: the caller supplies the clock, the power state and the lid. Every safety cutoff lives here, so the keeper enforces them whatever the app sends.
/// It sits beside the wire types it decides on, because the power module and this one cannot see each other; the keeper reads the power state and passes it in.
public enum HoldPolicy {
    /// On battery the hold lets go at or below `floor` percent and comes back only at `floor + hysteresis`, so a charge hovering at the line does not flap.
    public static let floor = 30, hysteresis = 5
    /// A closed lid on battery stays awake this long at most, counted from when it was both, because a laptop in a bag cannot be told apart from one on a desk.
    public static let lidBatteryCap: TimeInterval = 1_800
    /// No hold runs longer than a day without every reason lapsing first, except Always on while on power.
    public static let ceiling: TimeInterval = 86_400
    /// How long the last reasons outlive a dropped link to the app, so a reconnect does not release a closed lid and put it to sleep.
    public static let grace: TimeInterval = 120

    public enum Decision: Equatable, Sendable { case release(KeeperStatus.Release), holdOpen(HoldReason), holdLid(HoldReason) }

    /// `holding` is whether the last decision held, which only the battery hysteresis reads. `heldSince` is when reasons became continuously live; `lidOnBatterySince` is when the lid was
    /// closed on battery. Low Power Mode never releases. A lid closed with an external display counts as open, since the Mac then runs as a desktop. O(reasons).
    public static func decide(percent: Int?, onBattery: Bool, thermal: ProcessInfo.ThermalState, reasons: [HoldReason], lidClosed: Bool, externalDisplay: Bool, lidAllowed: Bool,
                              now: Date, holding: Bool, lidOnBatterySince: Date?, heldSince: Date?) -> Decision {
        let live = reasons.filter { $0.until > now }
        guard let top = longest(live) else { return .release(.idle) }
        if let heldSince, now.timeIntervalSince(heldSince) >= ceiling { return .release(.ceiling) }
        if thermal == .critical { return .release(.critical) }
        if onBattery, let percent, percent <= (holding ? floor : floor + hysteresis - 1) { return .release(.battery) }
        guard lidClosed, !externalDisplay else { return .holdOpen(top) }
        if thermal == .serious { return .release(.thermal) }
        guard lidAllowed else { return .release(.idle) }
        guard onBattery else { return .holdLid(top) }
        guard let task = longest(live.filter { $0.kind == .task }), now.timeIntervalSince(lidOnBatterySince ?? now) < lidBatteryCap else { return .release(.lidOnBattery) }
        return .holdLid(task)
    }

    /// When reasons became continuously live. Always on, on power, has no day limit, so its clock starts when the charger comes out.
    public static func heldSince(_ previous: Date?, now: Date, reasons: [HoldReason], onBattery: Bool) -> Date? {
        reasons.isEmpty || (!onBattery && reasons.contains { $0.kind == .alwaysOn }) ? nil : previous ?? now
    }

    private static func longest(_ reasons: [HoldReason]) -> HoldReason? { reasons.max { $0.until < $1.until } }
}
