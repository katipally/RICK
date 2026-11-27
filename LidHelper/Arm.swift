import Foundation
import os
import RPower

/// Whether a closed lid keeps the Mac awake. It stays on only while a caller keeps renewing it, and never past the ceiling.
final class Arm: @unchecked Sendable {
    static let ceiling: TimeInterval = 8 * 3600 + 15 * 60

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.katipally.rick.lidhelper.lease")
    private let log = Logger(subsystem: "com.katipally.rick.lidhelper", category: "arm")
    private var on = false
    private var armedAt: Date?
    private var leaseEnds: Date?
    private var owner: ObjectIdentifier?
    /// Set when the ceiling ended an arm. Renewals are refused until someone asks for off.
    private var capped = false
    private var generation = 0

    func set(_ wanted: Bool, lease: Int, by caller: ObjectIdentifier) -> (ok: Bool, error: String?) {
        lock.withLock {
            guard wanted else {
                capped = false
                return (reset(), nil)
            }
            guard !capped else { return (false, "The 8 hour limit was reached. Turn it off first.") }
            guard LidHelperRules.acceptsLease(lease) else { return (false, "A lease is 1 to \(LidHelperRules.longestLease) seconds.") }
            if !on {
                guard Pmset.setSleepDisabled(true) else { return (false, "pmset did not turn it on.") }
                (on, armedAt) = (true, .now)
            }
            owner = caller
            leaseEnds = Date.now.addingTimeInterval(Double(lease))
            schedule()
            return (true, nil)
        }
    }

    func status() -> (on: Bool, leaseEnds: Date?) { lock.withLock { (on, leaseEnds) } }

    /// A connection that dies takes its arm with it.
    func release(by caller: ObjectIdentifier) {
        lock.withLock { if owner == caller { _ = reset() } }
    }

    /// Back to the system default. Runs at launch whatever the state was, because a crash can leave it on.
    @discardableResult
    func resetNow() -> Bool { lock.withLock { reset() } }

    /// Call with the lock held.
    private func reset() -> Bool {
        generation += 1
        (armedAt, leaseEnds, owner) = (nil, nil, nil)
        let done = Pmset.setSleepDisabled(false)
        on = !done
        if !done { log.error("pmset could not turn sleep back on") }
        return done
    }

    private func schedule() {
        guard let armedAt, let leaseEnds else { return }
        generation += 1
        let mine = generation
        let wait = max(0, min(leaseEnds, armedAt.addingTimeInterval(Self.ceiling)).timeIntervalSinceNow)
        queue.asyncAfter(deadline: .now() + wait) { [self] in expire(mine) }
    }

    private func expire(_ mine: Int) {
        lock.withLock {
            guard mine == generation, let armedAt, let leaseEnds else { return }
            if Date.now >= armedAt.addingTimeInterval(Self.ceiling) { capped = true; _ = reset() }
            else if Date.now >= leaseEnds { _ = reset() }
            else { schedule() }
        }
    }
}
