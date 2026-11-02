import Foundation
import Network

/// The part of `CloudRelay` a meeting uses, so a test can stand in for iCloud.
public protocol RelayChannel: Sendable {
    func account() async -> RelayAccount
    func save(_ models: [any RelayModel]) async throws
    func delete(_ names: [String]) async throws
    func fetchChanges(everything: Bool) async throws -> RelayChanges
}

extension CloudRelay: RelayChannel {}

/// How a meeting touches the network, replaceable so a test can meet on loopback. The defaults ask STUN, and punch only when each side's probes could reach the other.
public struct PunchSeams: Sendable {
    public var gather: @Sendable (PunchSockets, _ nonce: Data, _ certificate: Data) async -> PunchInfo = { PunchInfo(nonce: $1, await $0.gather(), certificate: $2) }
    public var punch: @Sendable (PunchSockets, _ ours: PunchInfo, _ peer: PunchInfo, Punch.Role, _ window: TimeInterval) async -> Punched? = { sockets, ours, peer, role, window in
        ours.reaches(peer) && peer.reaches(ours) ? await sockets.punch(peer, as: role, window: window) : nil
    }
    public init() {}
}

/// A phone and its Mac meeting through iCloud (offer, answer), then STUN and a UDP punch, then a QUIC stream pinned to certificates made for the meeting. Each side makes one attempt
/// and returns nil on any failure: the local network path is the one that has to work, and a person is waiting, so nothing here retries.
public enum Rendezvous {
    /// The phone's whole attempt. The Lock Screen buttons wait 25 s for a link in all, and the local network gets its turn first.
    public static let phoneLimit: TimeInterval = 20
    /// The Mac's whole attempt, from reading the offer to the stream: the phone's limit plus the wait for the Mac to notice the offer.
    public static let macLimit: TimeInterval = 25
    /// How long the phone waits for an answer. The Mac looks for offers every `Relay.pollInterval(waiting: true)` seconds.
    static let answerWait: TimeInterval = 12

    public struct Meeting: Sendable {
        public let connection: NWConnection
        public let remote: HostPort
        /// Ends whatever keeps the stream's QUIC connection alive. Call it when the link closes.
        public let release: @Sendable () -> Void
    }

    /// The phone's side: leaves an offer for `macID`, waits for the answer, punches, and opens the stream.
    public static func dial(relay: any RelayChannel, macID: UUID, deviceID: UUID, seams: PunchSeams = PunchSeams(), limit: TimeInterval = phoneLimit) async -> Meeting? {
        let deadline = ContinuousClock.now + .seconds(limit)
        guard let sockets = try? PunchSockets(), let identity = try? DirectIdentity() else { return nil }
        let ours = await seams.gather(sockets, PunchInfo.newNonce(), identity.fingerprint)
        let offer = RelayOffer(macID: macID, deviceID: deviceID, info: ours)
        defer { Task { try? await relay.delete([offer.recordName]) } }
        guard (try? await relay.save([offer])) != nil,
              let answer = await answer(to: offer, from: relay, until: min(deadline, ContinuousClock.now + .seconds(answerWait))), let pin = answer.info.pin,
              let path = await seams.punch(sockets, ours, answer.info, .phone, min(Punch.phoneWindow, remaining(deadline) - 4)),
              let connection = try? await Direct.connect(path, nonce: ours.nonce, trust: DirectTrust(identity: identity, peer: pin), window: remaining(deadline)) else { return nil }
        return Meeting(connection: connection, remote: path.remote, release: { connection.cancel() })
    }

    /// The Mac's side: answers `offer` and waits for the phone's stream. The caller has already decided the offer comes from a phone it trusts.
    public static func respond(to offer: RelayOffer, relay: any RelayChannel, seams: PunchSeams = PunchSeams(), limit: TimeInterval = macLimit, now: Date = .now) async -> Meeting? {
        let deadline = ContinuousClock.now + .seconds(limit)
        guard offer.expiresAt > now, offer.info.isValid, let pin = offer.info.pin, let sockets = try? PunchSockets(), let identity = try? DirectIdentity() else { return nil }
        let ours = await seams.gather(sockets, offer.info.nonce, identity.fingerprint)
        let answer = RelayAnswer(macID: offer.macID, deviceID: offer.deviceID, info: ours)
        defer { Task { try? await relay.delete([offer.recordName, answer.recordName]) } }
        guard (try? await relay.save([answer])) != nil, let path = await seams.punch(sockets, ours, offer.info, .mac, min(Punch.macWindow, remaining(deadline) - 5)),
              let listener = try? await Direct.listen(path, nonce: ours.nonce, trust: DirectTrust(identity: identity, peer: pin)) else { return nil }
        guard let connection = try? await listener.accept(window: remaining(deadline)) else { return nil }
        return Meeting(connection: connection, remote: path.remote, release: { listener.cancel() })
    }

    /// The answer to `offer`, polled every `Relay.meetInterval` until `end`. Another nonce, another phone's or an expired record is not the answer.
    private static func answer(to offer: RelayOffer, from relay: any RelayChannel, until end: ContinuousClock.Instant) async -> RelayAnswer? {
        var everything = true
        while ContinuousClock.now < end, !Task.isCancelled {
            if let changes = try? await relay.fetchChanges(everything: everything) {
                everything = false
                for case .answer(let found) in changes.items where found.deviceID == offer.deviceID && found.macID == offer.macID && found.info.nonce == offer.info.nonce && found.expiresAt > Date() { return found }
            }
            try? await Task.sleep(for: .seconds(Relay.meetInterval))
        }
        return nil
    }

    private static func remaining(_ deadline: ContinuousClock.Instant) -> TimeInterval {
        let left = deadline - ContinuousClock.now
        return max(Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18, 1)
    }
}
