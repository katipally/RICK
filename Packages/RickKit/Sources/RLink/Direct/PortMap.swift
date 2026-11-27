import Foundation
import os
#if os(macOS)
import SystemConfiguration
#endif

/// The packets of NAT-PMP (RFC 6886) and PCP (RFC 6887), which a router answers on UDP 5351 of its own address, to have it forward one UDP port to this Mac.
enum PortMap {
    static let routerPort: UInt16 = 5351

    /// The default router and this Mac's own IPv4 address on the way to it.
    struct Route: Sendable {
        var router: HostPort
        var client: [UInt8]
        var clientHost: String { HostPort(octets: client, port: 0).host }
    }

    /// Nil off the Mac, or when no IPv4 default route is up. Reads the system's network state, which costs no packet.
    static func route() -> Route? {
        #if os(macOS)
        guard let store = SCDynamicStoreCreate(nil, "com.katipally.rick.link.portmap" as CFString, nil, nil),
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let router = (global["Router"] as? String).flatMap({ HostPort(host: $0, port: routerPort) }), router.octets.count == 4,
              let name = global["PrimaryInterface"] as? String,
              let interface = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/IPv4" as CFString) as? [String: Any],
              let client = (interface["Addresses"] as? [String])?.first.flatMap({ HostPort(host: $0, port: 0)?.octets }), client.count == 4 else { return nil }
        return Route(router: router, client: client)
        #else
        return nil
        #endif
    }

    /// 60 bytes: the 24 of a MAP request, then the 36 of its payload. `external` is the port asked for, and the one to remove with `lifetime` 0.
    static func pcpRequest(nonce: [UInt8], client: [UInt8], port: UInt16, external: UInt16, lifetime: UInt32) -> Data {
        let mappedClient = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF] + client
        let header: [UInt8] = [2, 1, 0, 0] + be32(lifetime) + mappedClient
        let payload: [UInt8] = nonce + [17, 0, 0, 0] + be16(port) + be16(external) + [UInt8](repeating: 0, count: 16)
        return Data(header + payload)
    }

    /// The external address a successful MAP reply to this nonce grants, public or not.
    static func pcpMapped(_ data: Data, nonce: [UInt8]) -> HostPort? {
        let b = [UInt8](data)
        guard b.count >= 60, b[0] == 2, b[1] == 0x81, b[3] == 0, Array(b[24..<36]) == nonce, b[36] == 17, b[44..<54].allSatisfy({ $0 == 0 }), b[54] == 0xFF, b[55] == 0xFF else { return nil }
        return HostPort(octets: Array(b[56..<60]), port: be16(b, 42))
    }

    /// `pcpMapped`, when the address is a public one.
    static func pcpGrant(_ data: Data, nonce: [UInt8]) -> HostPort? {
        pcpMapped(data, nonce: nonce).flatMap { $0.isPublicIPv4 ? $0 : nil }
    }

    static func pmpRequest(port: UInt16, external: UInt16, lifetime: UInt32) -> Data { Data([0, 1, 0, 0] + be16(port) + be16(external) + be32(lifetime)) }
    static let pmpAddressRequest = Data([0, 0])

    static func pmpAddress(_ data: Data) -> [UInt8]? {
        let b = [UInt8](data)
        return b.count >= 12 && b[0] == 0 && b[1] == 128 && b[2] == 0 && b[3] == 0 ? Array(b[8..<12]) : nil
    }

    /// The external port a successful UDP mapping reply for `port` grants.
    static func pmpPort(_ data: Data, port: UInt16) -> UInt16? {
        let b = [UInt8](data)
        return b.count >= 16 && b[0] == 0 && b[1] == 129 && b[2] == 0 && b[3] == 0 && be16(b, 8) == port && be16(b, 10) != 0 ? be16(b, 10) : nil
    }

    private static func be16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }
    private static func be32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> (24 - 8 * $0) & 0xFF) } }
    private static func be16(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) << 8 | UInt16(b[at + 1]) }
}

/// One UDP port of this Mac that the router forwards to, which gives a peer an address that takes its first packet with no punch and gets through a NAT that maps every destination
/// differently. NAT-PMP and PCP are asked together on one socket, UPnP IGD only when neither answers. The mapping is renewed while it is held and removed by `release`; a Mac that
/// dies leaves it for `lease` seconds. Every step fails quietly, so a network with no such router costs a second or so, in parallel with the STUN queries.
final class PortMapping: @unchecked Sendable {
    /// Long enough to ride out a missed renewal, short enough that a Mac which crashes or loses power leaves the router's table clean within two minutes.
    static let lease: UInt32 = 120
    /// Renewals that may fail in a row before it is left to expire.
    private static let misses = 3

    private enum Method: Sendable { case pcp(nonce: [UInt8]), natpmp, upnp(UPnP.Control) }
    private struct State { var renewal: Task<Void, Never>?; var released = false }

    let external: HostPort
    private let port: UInt16
    private let route: PortMap.Route
    private let method: Method
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(port: UInt16, route: PortMap.Route, method: Method, external: HostPort) {
        (self.port, self.route, self.method, self.external) = (port, route, method, external)
        let renewal = Task { [weak self] in _ = await self?.renew() }
        state.withLock { $0.renewal = renewal }
    }

    deinit { release() }

    /// Asks the router to forward `port` and returns the mapping, or nil within `seconds` when it will not. Nothing is left behind when it is cancelled.
    static func open(port: UInt16, within seconds: TimeInterval = 4) async -> PortMapping? {
        guard let route = PortMap.route() else { return nil }
        return await withTaskGroup(of: PortMapping?.self) { group in
            group.addTask { await ask(port: port, route: route) }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Takes the mapping off the router now. Safe to call from every owner, and the one packet is sent before it returns, so quitting does not lose it.
    func release() {
        let first = state.withLock { s -> Bool in
            s.renewal?.cancel()
            defer { s.released = true }
            return !s.released
        }
        guard first else { return }
        let granted = external.port
        switch method {
        case .pcp(let nonce): Self.send(PortMap.pcpRequest(nonce: nonce, client: route.client, port: port, external: granted, lifetime: 0), to: route)
        case .natpmp: Self.send(PortMap.pmpRequest(port: port, external: 0, lifetime: 0), to: route)
        case .upnp(let control): Task { await UPnP.delete(control, external: granted) }
        }
    }

    // MARK: Asking

    private static func ask(port: UInt16, route: PortMap.Route) async -> PortMapping? {
        var found = await exchange(port: port, route: route).map { ($0.method, $0.external) }
        if found == nil, !Task.isCancelled, let upnp = await UPnP.open(port: port, route: route, lease: lease) { found = (.upnp(upnp.control), upnp.external) }
        guard let (method, external) = found else { return nil }
        let mapping = PortMapping(port: port, route: route, method: method, external: external)
        if Task.isCancelled { mapping.release() }
        return mapping.state.withLock { $0.released } ? nil : mapping
    }

    /// PCP, NAT-PMP's mapping and its address query go out together and again twice (RFC 6886 starts at 250 ms and doubles; this stays near a second), and the first complete answer wins.
    /// A mapping the router grants but whose external address is not public (double NAT, CGNAT) is removed at once, not left for the lease, and so is one still waiting for its address when this ends.
    private static func exchange(port: UInt16, route: PortMap.Route) async -> (method: Method, external: HostPort)? {
        guard let socket = UDPSocket(ipv6: false, port: 0) else { return nil }
        defer { socket.close() }
        let nonce = [UInt8](Data.random(12))
        let requests = [PortMap.pcpRequest(nonce: nonce, client: route.client, port: port, external: port, lifetime: lease), PortMap.pmpRequest(port: port, external: port, lifetime: lease), PortMap.pmpAddressRequest]
        var address: [UInt8]?, externalPort: UInt16?, refusedPCP: UInt16?
        let start = ContinuousClock.now
        for until in [0.25, 0.75, 1.25] {
            requests.forEach { socket.send($0, to: route.router) }
            let end = start + .seconds(until)
            while ContinuousClock.now < end, !Task.isCancelled {
                guard let (datagram, _) = await awaitDatagram(on: [socket], timeout: end - ContinuousClock.now) else { break }
                guard datagram.from == route.router else { continue }
                if let mapped = PortMap.pcpMapped(datagram.bytes, nonce: nonce) {
                    if mapped.isPublicIPv4 { return (.pcp(nonce: nonce), mapped) }
                    refusedPCP = mapped.port
                }
                address = PortMap.pmpAddress(datagram.bytes) ?? address
                externalPort = PortMap.pmpPort(datagram.bytes, port: port) ?? externalPort
                if let address, let externalPort, case let external = HostPort(octets: address, port: externalPort), external.isPublicIPv4 { return (.natpmp, external) }
            }
        }
        if let refusedPCP { send(PortMap.pcpRequest(nonce: nonce, client: route.client, port: port, external: refusedPCP, lifetime: 0), to: route) }
        if externalPort != nil { send(PortMap.pmpRequest(port: port, external: 0, lifetime: 0), to: route) }
        return nil
    }

    // MARK: Keeping

    private func renew() async {
        var failed = 0
        while !Task.isCancelled, failed < Self.misses {
            guard (try? await Task.sleep(for: .seconds(Self.lease / 2))) != nil else { return }
            failed = await refresh() ? 0 : failed + 1
        }
    }

    private func refresh() async -> Bool {
        switch method {
        case .pcp(let nonce):
            return await roundTrip(PortMap.pcpRequest(nonce: nonce, client: route.client, port: port, external: external.port, lifetime: Self.lease)) { PortMap.pcpGrant($0, nonce: nonce) != nil }
        case .natpmp:
            let internalPort = port
            return await roundTrip(PortMap.pmpRequest(port: internalPort, external: external.port, lifetime: Self.lease)) { PortMap.pmpPort($0, port: internalPort) != nil }
        case .upnp(let control):
            return await UPnP.add(control, port: port, external: external.port, client: route.clientHost, lease: Self.lease)
        }
    }

    /// Whether `accepts` takes an answer to `request` within a second, asking twice.
    private func roundTrip(_ request: Data, accepts: @Sendable (Data) -> Bool) async -> Bool {
        guard let socket = UDPSocket(ipv6: false, port: 0) else { return false }
        defer { socket.close() }
        let start = ContinuousClock.now
        for until in [0.5, 1.0] {
            socket.send(request, to: route.router)
            let end = start + .seconds(until)
            while ContinuousClock.now < end, !Task.isCancelled {
                guard let (datagram, _) = await awaitDatagram(on: [socket], timeout: end - ContinuousClock.now) else { break }
                if datagram.from == route.router, accepts(datagram.bytes) { return true }
            }
        }
        return false
    }

    private static func send(_ packet: Data, to route: PortMap.Route) {
        guard let socket = UDPSocket(ipv6: false, port: 0) else { return }
        socket.send(packet, to: route.router)
        socket.close()
    }
}
