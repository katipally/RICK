import Foundation

/// How two peers open a path when one NAT gives every destination its own port (a symmetric NAT). A plain punch cannot, because the port the peer must send to is known only after
/// the first packet. So it plays the odds: the hard side sends from `sockets` ports at the easy side's one address, and the easy side sends at `pool` ports of the hard side's
/// address, which opens its filter for the ports that pair up. On a NAT that picks ports at random that is about `1 - e^(-sockets x pool / 64512)`, 87% for these numbers, and a NAT
/// that counts up is found at once from `Hint.ports`. Two symmetric NATs have no easy side, so nothing is tried there: it would need both sides to guess, with this budget a few percent at best.
enum Birthday: Equatable, Sendable {
    /// This side's NAT is symmetric: it opens many sockets, each sending to `toward`, the peer's mapped address.
    case hard(toward: HostPort)
    /// The peer's NAT is symmetric: this side sends to ports of the hint's address.
    case spray(Hint)

    /// Sockets the hard side holds, the primary one included. The soft file limit is 256 on both platforms, so this stays a quarter of it.
    static let sockets = 64
    /// Distinct ports the easy side aims at: 4096 packets at most over `Punch.macWindow`, 1280 over `Punch.phoneWindow`, 21 bytes each.
    static let pool = 2048
    static let perRound = 64
    static let maxPackets = 4096
    /// Ports tried right after the last one the hint shows, when it shows a small constant step.
    private static let predicted = pool / 4
    private static let ports = 1024...65535

    /// What this side should do for `peer`, or nil. Only the offer carries `birthday`, so either side reads it. IPv6 on both ends or a router mapping on either end already
    /// give a way that needs none of this, and a symmetric NAT on both ends or on neither gives no easy side.
    static func plan(ours: PunchInfo, peer: PunchInfo) -> Birthday? {
        let hard = ours.nat == .symmetric
        guard (ours.birthday ?? peer.birthday) == true, hard != (peer.nat == .symmetric), ours.open != true, peer.open != true,
              !(ours.usable.contains { $0.address.isIPv6 } && peer.usable.contains { $0.address.isIPv6 }) else { return nil }
        if hard { return peer.usable.first { $0.kind == .mapped && $0.address.isPublicIPv4 }.map { Birthday.hard(toward: $0.address) } }
        guard ours.usable.contains(where: { $0.kind == .mapped && !$0.address.isIPv6 }), let hint = peer.hint, HostPort(host: hint.host, port: 1)?.isPublicIPv4 == true else { return nil }
        return .spray(hint)
    }

    /// `pool` distinct ports, the predicted ones first and random ones after. O(pool).
    static func targets(_ hint: Hint) -> [HostPort] {
        var seen = Set<UInt16>(), ordered: [UInt16] = []
        func add(_ port: Int) { if ports.contains(port), seen.insert(UInt16(port)).inserted { ordered.append(UInt16(port)) } }
        if hint.ports.count >= 2 {
            let step = Int(hint.ports[1]) - Int(hint.ports[0])
            if step != 0, abs(step) <= 16 { (1...predicted).forEach { add(Int(hint.ports[1]) + step * $0) } }
        }
        while ordered.count < pool { add(Int.random(in: ports)) }
        return ordered.compactMap { HostPort(host: hint.host, port: $0) }
    }
}
