import Foundation
import os
import RPower

/// Whether a closed lid keeps the Mac awake. It stays on only while a caller keeps renewing it, never through heat, a low battery or a long stretch on battery, and a lapsed lease past the ceiling ends it for good.
/// A caller still renewing at the ceiling starts a new day: the keeper owns the day limit, and Always on has none on power.
/// While on it reads the flag back 5 s after setting it and every 30 s after, because another keep-awake tool can turn sleep back on under it.
final class Arm: @unchecked Sendable {
    private static let settle: TimeInterval = 5, recheck: TimeInterval = 30

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.katipally.rick.lidhelper.lease")
    private let log = Logger(subsystem: "com.katipally.rick.lidhelper", category: "arm")
    private var on = false
    private var armedAt: Date?
    private var leaseEnds: Date?
    private var nextCheck: Date?
    private var batterySince: Date?
    private var owner: ObjectIdentifier?
    /// Set when the ceiling, another app or a cutoff ended an arm. Renewals are refused with it until someone asks for off.
    private var refusal: String?
    private var generation = 0

    func set(_ wanted: Bool, lease: Int, by caller: ObjectIdentifier) -> (ok: Bool, error: String?) {
        lock.withLock {
            guard wanted else {
                refusal = nil
                return (reset(), nil)
            }
            if let refusal { return (false, refusal) }
            guard LidHelperRules.acceptsLease(lease) else { return (false, "A lease is 1 to \(LidHelperRules.longestLease) seconds.") }
            let now = Date.now, power = PowerMonitor.read()
            batterySince = power.onBattery ? batterySince ?? now : nil
            if let why = LidHelperRules.refusal(power, onBatterySince: batterySince, now: now) {
                if on { _ = reset() }
                return (false, why)
            }
            if !on {
                guard Pmset.setSleepDisabled(true) else { return (false, "pmset did not turn it on.") }
                (on, armedAt, nextCheck) = (true, now, now.addingTimeInterval(Self.settle))
            }
            owner = caller
            leaseEnds = now.addingTimeInterval(Double(lease))
            schedule()
            return (true, nil)
        }
    }

    func status() -> (on: Bool, leaseEnds: Date?) { lock.withLock { (on, leaseEnds) } }

    /// A connection that dies takes its arm with it.
    func release(by caller: ObjectIdentifier) {
        lock.withLock { if owner == caller { _ = reset() } }
    }

    /// Back to the system default. Runs at launch and on SIGTERM whatever the state was, because a crash or an unregister can leave it on.
    @discardableResult
    func resetNow() -> Bool { lock.withLock { reset() } }

    /// Call with the lock held.
    private func reset() -> Bool {
        generation += 1
        (armedAt, leaseEnds, nextCheck, batterySince, owner) = (nil, nil, nil, nil, nil)
        let done = Pmset.setSleepDisabled(false)
        on = !done
        if !done { log.error("pmset could not turn sleep back on") }
        return done
    }

    /// Call with the lock held.
    private func schedule() {
        guard let armedAt, let leaseEnds, let nextCheck else { return }
        generation += 1
        let mine = generation
        let wait = max(0, min(leaseEnds, nextCheck, armedAt.addingTimeInterval(LidHelperRules.ceiling)).timeIntervalSinceNow)
        queue.asyncAfter(deadline: .now() + wait) { [self] in tick(mine) }
    }

    private func tick(_ mine: Int) {
        lock.withLock {
            guard mine == generation, on, let armedAt, let leaseEnds, let nextCheck else { return }
            let now = Date.now
            if now >= armedAt.addingTimeInterval(LidHelperRules.ceiling) {
                guard now < leaseEnds else { return end("The one day limit was reached. Turn it off first.") }
                self.armedAt = now
            }
            if now >= leaseEnds { _ = reset(); return }
            if now >= nextCheck {
                let power = PowerMonitor.read()
                batterySince = power.onBattery ? batterySince ?? now : nil
                if let why = LidHelperRules.refusal(power, onBatterySince: batterySince, now: now) { return end(why) }
                if Pmset.sleepDisabled() != true {
                    log.error("Another app turned sleep back on, so the closed-lid hold stopped")
                    return end(LidHelperRules.conflict)
                }
                self.nextCheck = now.addingTimeInterval(Self.recheck)
            }
            schedule()
        }
    }

    /// Call with the lock held.
    private func end(_ why: String) {
        refusal = why
        _ = reset()
    }
}
