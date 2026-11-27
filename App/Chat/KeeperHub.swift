import Foundation
import Observation
import REngine
import RHome
import RPhone

/// Rick's end of the keeper link. The keeper (`rick-keeper`) holds the Mac awake for the iPhone even while Rick is not running; this hub carries the app's pushes to it and the keeper's status back.
/// Every push gets a sequence number and waits in a ring until the keeper says it finished it, so a dropped link or a restarted keeper loses nothing the ring still holds.
@MainActor @Observable
final class KeeperHub: KeeperEndpoint {
    private struct Item { let seq: UInt64, push: KeeperPush, at: Date }

    static let ringLimit = 200
    static let ringAge: TimeInterval = 30 * 60

    /// Names this run of the app. A keeper that last talked to another epoch has acked nothing of this one.
    let epoch = UUID().uuidString
    /// What the keeper last reported, or nil while no keeper is linked.
    private(set) var status: KeeperStatus?

    /// Writes one push to the keeper's connection; false when none is linked. The engine server supplies it.
    @ObservationIgnored var sender: @Sendable (UInt64, KeeperPush) -> Bool = { _, _ in false }
    @ObservationIgnored var now: () -> Date = { .now }
    @ObservationIgnored private var seq: UInt64 = 0
    @ObservationIgnored private var ring: [Item] = []
    /// False from an attach until its reply is on the wire, so the replay cannot overtake the reply that tells the keeper which epoch it is in.
    @ObservationIgnored private var attached = false

    // MARK: pushing

    /// Queues one push and sends it when the keeper is attached. Returns its sequence number.
    @discardableResult
    func push(_ push: KeeperPush) -> UInt64 {
        seq += 1
        ring.append(Item(seq: seq, push: push, at: now()))
        trim()
        if attached { _ = sender(seq, push) }
        return seq
    }

    /// Releases the link, so a stopped app answers the keeper's next attach as a new one.
    func stop() {
        attached = false
        status = nil
    }

    /// A push is stale after `ringAge`, and the oldest goes past `ringLimit`.
    private func trim() {
        let cutoff = now().addingTimeInterval(-Self.ringAge)
        ring.removeAll { $0.at < cutoff }
        if ring.count > Self.ringLimit { ring.removeFirst(ring.count - Self.ringLimit) }
    }

    // MARK: the keeper's calls

    func keeperCall(_ call: KeeperCall) async throws -> KeeperReply {
        switch call {
        case .attach(let epoch, let acked, let reported):
            attached = false
            if epoch == self.epoch { ring.removeAll { $0.seq <= acked } }
            update(reported)
            return .attached(epoch: self.epoch)
        case .done(let seq, let error):
            if let error { RickLog.error("Keeper could not finish push \(seq): \(error)") }
            ring.removeAll { $0.seq == seq }
            return .ok
        case .status(let reported):
            update(reported)
            return .ok
        }
    }

    /// Runs after an attach's reply was written: the pushes the keeper has not finished follow it, in order.
    func keeperAnswered(_ call: KeeperCall) async {
        guard case .attach = call else { return }
        attached = true
        for item in ring { if !sender(item.seq, item.push) { break } }
    }

    func keeperDropped() async {
        attached = false
        status = nil
    }

    private func update(_ reported: KeeperStatus) {
        guard status != reported else { return }
        status = reported
    }
}

extension KeeperStatus {
    var isHolding: Bool { if case .holding = hold { true } else { false } }

    /// Why the hold is not fully running although it is wanted, or nil.
    var holdRelease: HoldRelease? {
        switch hold {
        case .released(.battery): .batteryLow
        case .released(.thermal): .thermal
        case .released(.lowPower): .lowPower
        case .released(.timer): .timeCap
        case .released(.off): nil
        case .holding: lidFailed ? .helperUnavailable : nil
        }
    }
}
