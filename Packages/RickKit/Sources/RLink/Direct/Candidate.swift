import Foundation

/// An IP literal and a UDP port. The host is kept in the one spelling `inet_ntop` gives, so two copies of an address compare equal.
struct HostPort: Hashable, Codable, Sendable {
    let host: String
    let port: UInt16

    init?(host: String, port: UInt16) {
        guard let octets = Self.octets(of: host) else { return nil }
        self.init(octets: octets, port: port)
    }

    /// Four bytes for IPv4, sixteen for IPv6.
    init(octets: [UInt8], port: UInt16) {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(octets.count == 4 ? AF_INET : AF_INET6, octets, &text, socklen_t(text.count))
        (host, self.port) = (String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), port)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(host: try container.decode(String.self, forKey: .host), port: try container.decode(UInt16.self, forKey: .port)) else { throw LinkError.malformed }
        self = value
    }

    var isIPv6: Bool { host.contains(":") }
    var octets: [UInt8] { Self.octets(of: host) ?? [] }

    private static func octets(of host: String) -> [UInt8]? {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        if inet_pton(AF_INET6, host, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } }
        return nil
    }

    /// Whether a peer elsewhere could be sent a packet at it: a real unicast address and a port. IPv4 may be private (a LAN), IPv6 must be global unicast (`2000::/3`),
    /// which leaves out link-local, unique-local, loopback, multicast and IPv4-mapped ones.
    var isRoutable: Bool {
        let o = octets
        guard port != 0, !o.isEmpty else { return false }
        if o.count == 16 { return o[0] & 0xE0 == 0x20 }
        return o[0] != 0 && o[0] != 127 && o[0] < 224 && !(o[0] == 169 && o[1] == 254)
    }

    /// An IPv4 address the internet routes: not private, not carrier-grade shared (`100.64.0.0/10`), so a router that reports one has no NAT above it.
    var isPublicIPv4: Bool {
        let o = octets
        return isRoutable && o.count == 4 && o[0] != 10 && !(o[0] == 172 && o[1] & 0xF0 == 16) && !(o[0] == 192 && o[1] == 168) && !(o[0] == 100 && o[1] & 0xC0 == 64)
    }
}

/// An address the other side can try, with how it was found.
struct Candidate: Hashable, Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// An address an interface holds.
        case host
        /// The address a STUN server saw this socket come from.
        case mapped
    }

    var kind: Kind
    var address: HostPort

    init(_ kind: Kind, _ address: HostPort) { (self.kind, self.address) = (kind, address) }

    /// Higher is tried first: a host address before a mapped one (it needs no NAT), IPv6 before IPv4 (it usually needs none either).
    var priority: Int { (kind == .host ? 2 : 1) << 1 | (address.isIPv6 ? 1 : 0) }

    /// Whether it can be reached from outside the sender's own network.
    var reachableFromInternet: Bool { kind == .mapped || address.isIPv6 }
}

/// What kind of NAT maps the IPv4 socket, from what two STUN servers saw it as.
enum NAT: String, Codable, Sendable {
    /// Fewer than two answers, so nothing to compare.
    case unknown
    /// Every server saw one address and port, so a peer sent that address reaches the socket once the socket has sent to the peer.
    case consistent
    /// Each destination gets its own port, so the one a server saw is useless to a peer.
    case symmetric

    init(mapped: [HostPort]) {
        self = mapped.count < 2 ? .unknown : Set(mapped).count == 1 ? .consistent : .symmetric
    }
}

enum Candidates {
    /// Enough for a few interfaces and both families; more only makes the other side send more packets.
    static let limit = 8
    /// Private IPv4 interface addresses (docker, vmnet, VPNs) come in dozens and a peer elsewhere can use none of them, so they never take more than this.
    static let privateLimit = 4

    /// Routable, unique, best first, at most `limit`. Slots go to mapped addresses first, then global IPv6 interfaces, then up to `privateLimit` IPv4 interfaces, so a crowd of
    /// interfaces cannot push out the address a peer can actually reach. O(n log n).
    static func tidy(_ candidates: [Candidate]) -> [Candidate] {
        var best: [HostPort: Candidate] = [:]
        for candidate in candidates where candidate.address.isRoutable {
            if best[candidate.address].map({ $0.priority < candidate.priority }) ?? true { best[candidate.address] = candidate }
        }
        let ordered = best.values.sorted { ($0.priority, $1.address.host) > ($1.priority, $0.address.host) }
        var room = limit
        var kept: [Candidate] = []
        let tiers = [ordered.filter { $0.kind == .mapped }, ordered.filter { $0.kind == .host && $0.address.isIPv6 }, Array(ordered.filter { $0.kind == .host && !$0.address.isIPv6 }.prefix(privateLimit))]
        for tier in tiers {
            kept += tier.prefix(room)
            room = limit - kept.count
        }
        return ordered.filter(Set(kept).contains)
    }
}

/// What a symmetric NAT showed of itself: its public address and the port each STUN server saw, in the order asked. No peer can send to those ports, but the address says where to
/// aim, and two consecutive ports give the step of a NAT that counts up.
struct Hint: Codable, Equatable, Sendable {
    var host: String
    var ports: [UInt16]

    init(host: String, ports: [UInt16]) { (self.host, self.ports) = (host, ports) }
}

/// What one side found out about how it can be reached. IPv6 interface addresses are kept whatever their kind: the socket sends from one of them (a temporary one, usually), STUN's
/// IPv6 answer names that one, and a probe that arrives from an address nobody offered is tried back (`Punch.Session.receive`), so a stable address that is never the source costs nothing.
struct Gathering: Equatable, Sendable {
    var nat: NAT
    var candidates: [Candidate]
    /// Set for a symmetric IPv4 NAT, for the birthday paths (`Birthday`).
    private(set) var hint: Hint?
    /// A router forwards this socket's port (`PortMapping`), so no peer packet has to be opened for first.
    private(set) var open = false
    /// Whether anything in it could be reached from the internet. A phone that has nothing like that, or a Mac behind a symmetric NAT with no IPv6 and no router mapping, can only be reached by the birthday paths (`Birthday`), and otherwise stays on iCloud. Decided before the candidates are cut to `Candidates.limit`.
    private(set) var canPunch: Bool

    /// `local` are the addresses of the interfaces, each with the socket's port; the mapped ones are what STUN servers saw. A symmetric NAT's IPv4 mapping is left out because no peer can use it.
    init(local: [HostPort], mapped4: [HostPort], mapped6: [HostPort]) {
        nat = NAT(mapped: mapped4)
        let reflexive = (nat == .symmetric ? [] : Array(mapped4.prefix(1))) + mapped6
        let all = local.map { Candidate(.host, $0) } + reflexive.map { Candidate(.mapped, $0) }
        canPunch = all.contains { $0.address.isRoutable && $0.reachableFromInternet }
        candidates = Candidates.tidy(all)
        hint = nat == .symmetric ? mapped4.first.map { Hint(host: $0.host, ports: mapped4.map(\.port)) } : nil
    }

    /// The router forwards the socket's port to `external`. That address takes a packet from anyone, which is what a consistent NAT offers a peer, so it is reported as one.
    mutating func add(mapping external: HostPort) {
        (nat, hint, open, canPunch) = (.consistent, nil, true, true)
        candidates = Candidates.tidy(candidates + [Candidate(.mapped, external)])
    }
}

/// What each side tells the other through iCloud (`LinkRendezvous`: the offer out, the answer back) before they send each other packets.
struct PunchInfo: Codable, Equatable, Sendable {
    static let nonceSize = 16

    static func newNonce() -> Data { .random(nonceSize) }

    /// Chosen by the phone and echoed by the Mac. It rides an encrypted field of the offer and answer records, which only the person's own iCloud holds, and never goes on the wire in the clear: a probe proves it with a MAC and the QUIC handshake names it by hash. A probe without the proof is ignored, and so is a handshake that does not name it.
    var nonce: Data
    var nat: NAT
    var candidates: [Candidate]
    /// The fields below are optional so that an older peer, which ignores them, behaves as it did.
    var hint: Hint?
    /// On an offer: the phone allows the birthday paths, which cost sockets and packets, so it asks only after a network change or a retry.
    var birthday: Bool?
    /// A router forwards this side's port, so a peer needs no probe to be opened for.
    var open: Bool?

    init(nonce: Data = newNonce(), nat: NAT, candidates: [Candidate], hint: Hint? = nil, birthday: Bool? = nil, open: Bool? = nil) {
        (self.nonce, self.nat, self.candidates, self.hint, self.birthday, self.open) = (nonce, nat, candidates, hint, birthday, open)
    }

    init(nonce: Data = newNonce(), _ gathering: Gathering, birthday: Bool? = nil) {
        self.init(nonce: nonce, nat: gathering.nat, candidates: gathering.candidates, hint: gathering.hint, birthday: birthday, open: gathering.open ? true : nil)
    }

    var isValid: Bool { nonce.count == Self.nonceSize }

    /// The candidates worth sending to, whatever the peer wrote.
    var usable: [Candidate] { Candidates.tidy(candidates) }

    /// Whether probes from this side could arrive at `peer`, from both usable lists: IPv4 needs the peer's mapped address and an IPv4 address of our own (a socket sends to one family
    /// only), IPv6 needs a global address on both. The phone asks it of the Mac's answer and the Mac of the phone's offer, so each side checks the way in that it depends on.
    func reaches(_ peer: PunchInfo) -> Bool {
        let (ours, theirs) = (usable, peer.usable)
        return ours.contains { $0.address.isIPv6 } && theirs.contains { $0.address.isIPv6 }
            || ours.contains { !$0.address.isIPv6 } && theirs.contains { $0.kind == .mapped && !$0.address.isIPv6 }
    }
}
