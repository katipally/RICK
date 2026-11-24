import Foundation
import REngineWire
import RHome
import RPower

/// Keeps the Mac awake while the person wants Rick reachable, and lets go on low battery, Low Power Mode, or the time limit.
@MainActor final class AwakeHold {
    private static let leaseSeconds = 90
    private static let renewEvery = 30

    private(set) var state = KeeperStatus.Hold.released(.off)
    private(set) var lidAwake = false
    private(set) var snapshot = PowerMonitor.read()
    var onChange: () -> Void = {}
    /// Called once when a hold ends for a reason the person should hear about.
    var onRelease: (String) -> Void = { _ in }

    private let stay = StayAwake()
    private let lid = LidLink()
    private var monitor: PowerMonitor?
    private var armedAt: Date?
    private var lidWanted = false
    private var deadline: Task<Void, Never>?
    private var lease: Task<Void, Never>?

    private var isHolding: Bool { if case .holding = state { true } else { false } }

    func start() {
        monitor = PowerMonitor { [weak self] snapshot in
            self?.snapshot = snapshot
            self?.evaluate()
        }
        monitor?.start()
    }

    /// `armed` going from false to true starts the clock. Staying armed leaves it running, so the time limit cannot be dodged by editing settings.
    func configure(armed: Bool, lid: Bool) {
        lidWanted = lid
        if !armed { armedAt = nil } else if armedAt == nil { armedAt = .now }
        evaluate()
    }

    /// A full new stretch, for a hold that ran out.
    func rearm() {
        guard armedAt != nil else { return }
        armedAt = .now
        if isHolding { _ = try? stay.on(seconds: Int(HoldPolicy.maxHold)) }
        evaluate()
    }

    func shutdown() async {
        deadline?.cancel(); lease?.cancel(); lease = nil
        monitor?.stop()
        stay.off()
        state = .released(.off)
        _ = await lid.set(false)
    }

    private func evaluate() {
        let now = Date.now
        switch HoldPolicy.decide(snapshot, armedAt: armedAt, now: now, holding: isHolding) {
        case .hold:
            if !isHolding { begin(now) }
        case .release(let reason):
            stay.off()
            let next = KeeperStatus.Hold.released(KeeperStatus.Release(rawValue: reason.rawValue) ?? .off)
            if next != state, let text = notice(reason) { onRelease(text) }
            state = next
        }
        syncLid()
        scheduleDeadline()
        onChange()
    }

    private func begin(_ now: Date) {
        guard let armedAt else { return }
        do { state = .holding(since: try stay.on(seconds: max(1, Int(HoldPolicy.maxHold - now.timeIntervalSince(armedAt))), now: now)) } catch {
            RickLog.error("Could not hold the Mac awake: \(error.localizedDescription)")
        }
    }

    private func notice(_ reason: HoldPolicy.Release) -> String? {
        switch reason {
        case .battery: "Staying reachable paused: battery at \(snapshot.percent ?? HoldPolicy.floor)%."
        case .lowPower: "Low Power Mode is on."
        case .timer: "8 hour limit reached."
        case .off: nil
        }
    }

    /// The power monitor only speaks when the battery or Low Power Mode changes, so the time limit needs its own wake-up.
    private func scheduleDeadline() {
        deadline?.cancel(); deadline = nil
        guard isHolding, let armedAt else { return }
        let wait = max(0, HoldPolicy.maxHold - Date.now.timeIntervalSince(armedAt))
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { self?.evaluate() }
        }
    }

    private func syncLid() {
        let wanted = isHolding && lidWanted
        if wanted, lease == nil {
            lease = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let on = await self.lid.set(true, lease: Self.leaseSeconds)
                    if Task.isCancelled { return }
                    self.setLid(on)
                    try? await Task.sleep(for: .seconds(Self.renewEvery))
                }
            }
        } else if !wanted, lease != nil || lidAwake {
            lease?.cancel(); lease = nil
            setLid(false)
            Task { _ = await lid.set(false) }
        }
    }

    private func setLid(_ on: Bool) {
        guard lidAwake != on else { return }
        lidAwake = on
        onChange()
    }
}
