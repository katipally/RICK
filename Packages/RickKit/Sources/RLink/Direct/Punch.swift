import CryptoKit
import Foundation

/// The packets two peers send each other to open their NATs, and the rules for telling when a path works both ways.
public enum Punch {
    public enum Role: UInt8, Sendable { case phone, mac }

    /// Between rounds of probes. Short enough that the second side's NAT, which drops probes until its owner has sent one outward, costs a quarter second at worst;
    /// long enough that eight candidates for ten seconds is only 320 packets of 21 bytes.
    public static let interval: TimeInterval = 0.25
    /// The phone starts when the Mac's answer reaches it and gives up soon, because it is waiting on a person. The Mac starts when it answers and also waits out the relay's delay
    /// before the phone reads the answer (its poll is 10 s while it waits, plus CloudKit's own latency), so it keeps its NAT open longer.
    public static let phoneWindow: TimeInterval = 10
    public static let macWindow: TimeInterval = 30
    /// Extra confirmations sent once a path works, so a peer that missed the one reply still learns it. They are also the Mac's time to bind the QUIC listener.
    static let tail = 4
    static let tailInterval: TimeInterval = 0.05
    /// Peers learned from incoming probes (a symmetric NAT shows its real port there) are tried too, up to this many.
    static let maxTargets = 16

    /// When each round of probes goes out, in seconds from the start. O(window / interval).
    public static func schedule(window: TimeInterval) -> [TimeInterval] {
        window > 0 ? stride(from: 0, to: window, by: interval).map { $0 } : []
    }

    /// 21 bytes: a tag, the sender's role and whether it has heard the peer, then a MAC of those under the nonce. The nonce itself stays off the wire, because it also names the stream
    /// (`Direct.alpn`) and anyone who saw it in a probe could open one. A probe can still be replayed as it was sent, but not changed into one that claims more.
    struct Probe: Equatable {
        static let magic = Data("FBP1".utf8)
        var role: Role
        /// The sender has received a probe from the address this one is sent to, so that direction works.
        var echo: Bool
        var mac: Data

        private var flags: UInt8 { role.rawValue << 1 | (echo ? 1 : 0) }
        var encoded: Data { Self.magic + Data([flags]) + mac }

        init(nonce: Data, role: Role, echo: Bool) {
            (self.role, self.echo) = (role, echo)
            mac = Self.mac(nonce, flags: role.rawValue << 1 | (echo ? 1 : 0))
        }

        init?(_ data: Data) {
            let b = Data(data)
            guard b.count == Self.magic.count + 1 + PunchInfo.nonceSize, b.prefix(4) == Self.magic, b[b.startIndex + 4] < 4, let role = Role(rawValue: b[b.startIndex + 4] >> 1) else { return nil }
            (self.role, echo, mac) = (role, b[b.startIndex + 4] & 1 == 1, Data(b.suffix(PunchInfo.nonceSize)))
        }

        func isFrom(_ nonce: Data) -> Bool {
            zip(mac, Self.mac(nonce, flags: flags)).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
        }

        private static func mac(_ nonce: Data, flags: UInt8) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data("rick-direct/probe".utf8) + [flags], using: SymmetricKey(data: nonce)).prefix(PunchInfo.nonceSize))
        }
    }

    /// One side's view of a punch. A path is confirmed by a probe that says the peer heard us, which also proves we heard it.
    struct Session {
        enum Reaction: Equatable { case ignore, reply, confirmed }

        let nonce: Data
        let role: Role
        private(set) var targets: [HostPort]
        private var heard: Set<HostPort> = []

        init(nonce: Data, role: Role, targets: [Candidate]) {
            (self.nonce, self.role) = (nonce, role)
            self.targets = targets.map(\.address)
        }

        func probe(to target: HostPort) -> Data { Probe(nonce: nonce, role: role, echo: heard.contains(target)).encoded }

        /// A valid probe marks its sender heard and joins the targets, so a reply goes back to the address it really came from.
        mutating func receive(_ data: Data, from sender: HostPort) -> Reaction {
            guard let probe = Probe(data), probe.isFrom(nonce), probe.role != role else { return .ignore }
            heard.insert(sender)
            if !targets.contains(sender), targets.count < maxTargets { targets.append(sender) }
            return probe.echo ? .confirmed : .reply
        }
    }
}

/// A path that works both ways: the local port the probes went out from, which the stream must use again for the NAT mapping to hold, and the peer's address on it.
public struct Punched: Equatable, Sendable {
    public var port: UInt16
    public var remote: HostPort
}
