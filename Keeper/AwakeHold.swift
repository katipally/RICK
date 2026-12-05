import Foundation
import REngineWire
import RHome
import RPower

/// Holds the Mac awake while a reason from Rick.app is live and `HoldPolicy` allows it: a power assertion with the lid open, plus the root helper's lease with it closed.
/// Nothing is held without a reason, every hold ends at its reason's end time, and letting go of a closed lid with no external display puts the Mac to sleep.
@MainActor final class AwakeHold {
    private static let leaseSeconds = 90
    private static let renewEvery = 30

    private(set) var state = KeeperStatus.Hold.released(.idle)
    private(set) var reason: HoldReason?
    private(set) var lidAwake = false
    private(set) var lidFailed = false
    private(set) var snapshot = PowerMonitor.read()
    var onChange: () -> Void = {}

    private let stay = StayAwake()
    private let lid = LidLink()
    private var monitor: PowerMonitor?
    private lazy var observer = LidObserver { [weak self] in self?.evaluate() }
    private var reasons: [HoldReason] = []
    private var reachable = true
    private var lidAllowed = true
    private var heldSince: Date?
    private var lidOnBatterySince: Date?
    private var lidHeld = false
    /// Another app turned sleep back on under the helper. The closed lid is not held again until it opens.
    private var conflict = false
    private var deadline: Task<Void, Never>?
    private var lease: Task<Void, Never>?

    private var isHolding: Bool { if case .holding = state { true } else { false } }

    func start() {
        monitor = PowerMonitor { [weak self] snapshot in
            self?.snapshot = snapshot
            self?.evaluate()
        }
        monitor?.start()
        observer.start()
        evaluate()
    }

    /// `reachable` off drops the iPhone's reasons here too; `lid` off lets a closed lid sleep.
    func configure(reachable: Bool, lid: Bool) {
        (self.reachable, lidAllowed) = (reachable, lid)
        evaluate()
    }

    func update(_ reasons: [HoldReason]) {
        self.reasons = reasons
        evaluate()
    }

    /// The app's link dropped. Its reasons end within `HoldPolicy.grace` unless it comes back and sends them again, so a quit Rick holds nothing.
    func appGone() {
        let cutoff = Date.now.addingTimeInterval(HoldPolicy.grace)
        reasons = reasons.map { var kept = $0; kept.until = min(kept.until, cutoff); return kept }
        evaluate()
    }

    func shutdown() async {
        deadline?.cancel(); lease?.cancel(); lease = nil
        monitor?.stop()
        stay.off()
        (state, reason, lidHeld) = (.released(.idle), nil, false)
        setLid(false)
        _ = await lid.set(false)
    }

    private func evaluate() {
        let now = Date.now
        let closed = observer.closed, external = closed && LidObserver.externalDisplay
        if !closed { conflict = false }
        lidOnBatterySince = closed && !external && snapshot.onBattery ? lidOnBatterySince ?? now : nil
        let wanted = reasons.filter { $0.until > now && ($0.kind != .phone || reachable) }
        heldSince = wanted.isEmpty ? nil : heldSince ?? now
        var decision = HoldPolicy.decide(percent: snapshot.percent, onBattery: snapshot.onBattery, thermal: snapshot.thermal, reasons: wanted, lidClosed: closed, externalDisplay: external,
                                         lidAllowed: lidAllowed, now: now, holding: isHolding, lidOnBatterySince: lidOnBatterySince, heldSince: heldSince)
        if conflict, case .holdLid = decision { decision = .release(.conflict) }
        switch decision {
        case .holdOpen(let top), .holdLid(let top): hold(top, now)
        case .release(let why):
            stay.off()
            (state, reason) = (.released(why), nil)
        }
        if case .holdLid = decision { lidHeld = true } else { lidHeld = false }
        syncLid()
        scheduleDeadline(wanted, now)
        onChange()
    }

    /// The assertion ends at the reason's own end, so the system lets go even if this process stops answering.
    private func hold(_ top: HoldReason, _ now: Date) {
        reason = top
        let seconds = min(StayAwake.longest, max(1, Int(top.until.timeIntervalSince(now).rounded(.up))))
        do { state = .holding(since: try stay.on(seconds: seconds, now: now)) } catch {
            RickLog.error("Could not hold the Mac awake: \(error.localizedDescription)")
        }
    }

    /// The power monitor and the lid speak only on a change, so reason ends and the time caps need their own wake-up. Only future times count, so a cap already passed cannot spin.
    private func scheduleDeadline(_ wanted: [HoldReason], _ now: Date) {
        deadline?.cancel(); deadline = nil
        let next = (wanted.map(\.until) + [heldSince?.addingTimeInterval(HoldPolicy.ceiling), lidOnBatterySince?.addingTimeInterval(HoldPolicy.lidBatteryCap)].compactMap { $0 })
            .filter { $0 > now }.min()
        guard let next else { return }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(.now)))
            if !Task.isCancelled { self?.evaluate() }
        }
    }

    private func syncLid() {
        if lidHeld, lease == nil {
            lease = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let answer = await self.lid.set(true, lease: Self.leaseSeconds)
                    if Task.isCancelled { return }
                    if answer.error == LidHelperRules.conflict {
                        self.conflict = true
                        return self.evaluate()
                    }
                    self.setLid(answer.ok, failed: !answer.ok)
                    try? await Task.sleep(for: .seconds(Self.renewEvery))
                }
            }
        } else if !lidHeld, lease != nil || lidAwake {
            lease?.cancel(); lease = nil
            setLid(false)
            Task { [weak self] in
                guard let self else { return }
                _ = await lid.set(false)
                if !lidHeld, observer.closed, !LidObserver.externalDisplay { LidObserver.sleepNow() }
            }
        }
    }

    private func setLid(_ on: Bool, failed: Bool = false) {
        guard lidAwake != on || lidFailed != failed else { return }
        (lidAwake, lidFailed) = (on, failed)
        onChange()
    }
}
