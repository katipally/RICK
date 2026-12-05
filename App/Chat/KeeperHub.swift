import Foundation
import Observation
import REngine
import RHome
import RPhone

/// Rick's end of the keeper link. The keeper (`rick-keeper`) holds the Mac awake for the reasons this hub sends and reports how the hold stands.
/// Every push is the whole set of reasons, so the newest one is all the keeper needs: it is sent again at each attach, because the keeper lets reasons lapse while no app is linked.
@MainActor @Observable
final class KeeperHub: KeeperEndpoint {
    /// Names this run of the app. A keeper that last talked to another epoch has acked nothing of this one.
    let epoch = UUID().uuidString
    /// What the keeper last reported, or nil while no keeper is linked.
    private(set) var status: KeeperStatus?
    /// The reasons last sent.
    private(set) var reasons: [HoldReason] = []
    /// The end of a "keep awake" the person asked for on the Mac or the iPhone, or nil.
    private(set) var manualUntil: Date?

    /// Writes one push to the keeper's connection; false when none is linked. The engine server supplies it.
    @ObservationIgnored var sender: @Sendable (UInt64, KeeperPush) -> Bool = { _, _ in false }
    @ObservationIgnored private var seq: UInt64 = 0
    /// False from an attach until its reply is on the wire, so the resend cannot overtake the reply that tells the keeper which epoch it is in.
    @ObservationIgnored private var attached = false

    /// Sends `reasons` when they differ from the last set.
    func send(_ reasons: [HoldReason]) {
        guard reasons != self.reasons else { return }
        self.reasons = reasons
        push()
    }

    /// Keeps the Mac awake until `until`, at most `HoldPolicy.ceiling` from now; nil, or a time already past, ends it.
    func keepAwake(until: Date?) {
        manualUntil = until.map { min($0, .now.addingTimeInterval(HoldPolicy.ceiling)) }.flatMap { $0 > .now ? $0 : nil }
    }

    /// Releases the link, so a stopped app answers the keeper's next attach as a new one.
    func stop() {
        attached = false
        status = nil
    }

    private func push() {
        seq += 1
        if attached { _ = sender(seq, .reasons(reasons)) }
    }

    // MARK: the keeper's calls

    func keeperCall(_ call: KeeperCall) async throws -> KeeperReply {
        switch call {
        case .attach(_, _, let reported):
            attached = false
            update(reported)
            return .attached(epoch: epoch)
        case .done(let seq, let error):
            if let error { RickLog.error("Keeper could not finish push \(seq): \(error)") }
            return .ok
        case .status(let reported):
            update(reported)
            return .ok
        }
    }

    /// Runs after an attach's reply was written: the current reasons follow it under a new sequence number, so the keeper takes them whatever it acked before.
    func keeperAnswered(_ call: KeeperCall) async {
        guard case .attach = call else { return }
        attached = true
        push()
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

    /// Why the hold is not fully running although something wants it, or nil.
    var holdRelease: HoldRelease? {
        switch hold {
        case .released(.battery): .batteryLow
        case .released(.thermal): .thermal
        case .released(.critical): .critical
        case .released(.lidOnBattery): .lidOnBattery
        case .released(.conflict): .conflict
        case .released(.ceiling): .timeCap
        case .released(.idle): nil
        case .holding: lidFailed ? .helperUnavailable : nil
        }
    }
}
