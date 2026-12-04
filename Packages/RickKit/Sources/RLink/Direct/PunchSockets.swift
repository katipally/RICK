import Foundation
import os

struct Datagram: Sendable {
    var bytes: Data
    var from: HostPort
}

/// Resumes from whichever callback comes first and ignores the rest.
func firstResult<T: Sendable>(_ start: (_ finish: @escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let slot = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: continuation)
        start { result in slot.withLock { $0.take() }?.resume(with: result) }
    }
}

/// The next datagram on any of `sockets`, or nil after `timeout`. Sleeps in poll(2) off the cooperative pool.
func awaitDatagram(on sockets: [UDPSocket], timeout: Duration) async -> (Datagram, UDPSocket)? {
    let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
    let milliseconds = Int32(clamping: Int((max(0, seconds) * 1000).rounded(.up)))
    return await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            var watched = sockets.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            if poll(&watched, nfds_t(watched.count), milliseconds) > 0 {
                for (index, entry) in watched.enumerated() where entry.revents & Int16(POLLIN) != 0 {
                    if let datagram = sockets[index].read() { return continuation.resume(returning: (datagram, sockets[index])) }
                }
            }
            continuation.resume(returning: nil)
        }
    }
}

/// A non-blocking UDP socket of one family, bound to the wildcard address.
final class UDPSocket: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    let isIPv6: Bool
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    /// Port 0 lets the system choose. Reuse is on so the next owner of the port, the QUIC stack, is not kept out by this one lingering.
    init?(ipv6: Bool, port: UInt16) {
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        if ipv6 { setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size)) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var wildcard = Self.address(for: HostPort(octets: [UInt8](repeating: 0, count: ipv6 ? 16 : 4), port: port))
        let bound = withUnsafePointer(to: &wildcard.storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, wildcard.length) } }
        var local = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        guard bound == 0, named == 0, let bound = Self.hostPort(local) else { Darwin.close(fd); return nil }
        (self.fd, self.port, isIPv6) = (fd, bound.port, ipv6)
    }

    func send(_ data: Data, to target: HostPort) {
        guard target.isIPv6 == isIPv6 else { return }
        var address = Self.address(for: target)
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address.storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, address.length) } }
        }
    }

    func read() -> Datagram? {
        var buffer = [UInt8](repeating: 0, count: 1500)
        var from = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        // Held across the read so `close` cannot free the descriptor for reuse between the check and `recvfrom`; the socket is non-blocking.
        let count = isClosed.withLockUnchecked { (closed: inout Bool) -> Int in
            guard !closed else { return -1 }
            return withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) } }
        }
        guard count >= 0, let sender = Self.hostPort(from) else { return nil }
        return Datagram(bytes: Data(buffer.prefix(count)), from: sender)
    }

    /// Safe to call twice: `punch` closes and `deinit` closes again, and a second `close(2)` could hit a descriptor the QUIC stack has since been given.
    func close() {
        isClosed.withLock { (closed: inout Bool) in
            guard !closed else { return }
            closed = true
            Darwin.close(fd)
        }
    }

    private static func address(for target: HostPort) -> (storage: sockaddr_storage, length: socklen_t) {
        var storage = sockaddr_storage()
        let octets = target.octets
        if octets.count == 4 {
            var a = sockaddr_in()
            (a.sin_len, a.sin_family, a.sin_port) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(AF_INET), target.port.bigEndian)
            withUnsafeMutableBytes(of: &a.sin_addr) { $0.copyBytes(from: octets) }
            withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: a, as: sockaddr_in.self) }
            return (storage, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        var a = sockaddr_in6()
        (a.sin6_len, a.sin6_family, a.sin6_port) = (UInt8(MemoryLayout<sockaddr_in6>.size), sa_family_t(AF_INET6), target.port.bigEndian)
        withUnsafeMutableBytes(of: &a.sin6_addr) { $0.copyBytes(from: octets) }
        withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: a, as: sockaddr_in6.self) }
        return (storage, socklen_t(MemoryLayout<sockaddr_in6>.size))
    }

    static func hostPort(_ storage: sockaddr_storage) -> HostPort? {
        withUnsafeBytes(of: storage) { raw in
            switch Int32(storage.ss_family) {
            case AF_INET:
                let a = raw.load(as: sockaddr_in.self)
                return HostPort(octets: withUnsafeBytes(of: a.sin_addr) { Array($0) }, port: UInt16(bigEndian: a.sin_port))
            case AF_INET6:
                let a = raw.load(as: sockaddr_in6.self)
                return HostPort(octets: withUnsafeBytes(of: a.sin6_addr) { Array($0) }, port: UInt16(bigEndian: a.sin6_port))
            default: return nil
            }
        }
    }
}

/// The UDP sockets, IPv4 and IPv6 on one port, that a STUN query, the punch probes and then the QUIC stream all go out from. The NAT maps a socket's port, so the port is what has to
/// stay the same all the way; the stream takes it over by number, after `punch` closes these. One task at a time uses an instance.
final class PunchSockets: @unchecked Sendable {
    let port: UInt16
    private let sockets: [UDPSocket]
    /// The hard side of a `Birthday` holds more IPv4 sockets than the one, each on a port of its own.
    private let spares = OSAllocatedUnfairLock<[UDPSocket]>(initialState: [])

    /// Binds IPv4 first, then IPv6 on the same port (IPv6 is dropped when it cannot get it, which an IPv4-only host never notices). Throws when neither family binds.
    init() throws {
        for _ in 0..<8 {
            let first = UDPSocket(ipv6: false, port: 0)
            guard let first else { break }
            if let second = UDPSocket(ipv6: true, port: first.port) { (port, sockets) = (first.port, [first, second]); return }
            first.close()
        }
        if let only = UDPSocket(ipv6: false, port: 0) { (port, sockets) = (only.port, [only]) } else { throw DirectError.noSocket }
    }

    deinit { close() }

    func close() { (sockets + spares.withLock { $0 }).forEach { $0.close() } }

    // MARK: Gathering

    /// Asks each server about each family and reads the interfaces. Waits about three seconds at most, and answers with only the interfaces when offline.
    func gather(servers: [Stun.Server] = Stun.servers) async -> Gathering {
        struct Query {
            var socket: UDPSocket
            var server: HostPort
            var transaction = Stun.newTransaction()
            var answer: HostPort?
        }
        let resolved = await withTaskGroup(of: (UDPSocket, HostPort?).self) { group in
            for socket in sockets { for server in servers { group.addTask { (socket, await Self.resolve(server, ipv6: socket.isIPv6)) } } }
            return await group.reduce(into: [Query]()) { queries, found in found.1.map { queries.append(Query(socket: found.0, server: $0)) } }
        }
        var queries = resolved
        let start = ContinuousClock.now
        for round in Self.retransmits.indices {
            for query in queries where query.answer == nil { query.socket.send(Stun.request(transaction: query.transaction), to: query.server) }
            let until = start + .seconds(round + 1 < Self.retransmits.count ? Self.retransmits[round + 1] : Self.stunTimeout)
            while queries.contains(where: { $0.answer == nil }), ContinuousClock.now < until, !Task.isCancelled {
                guard let (datagram, _) = await receive(timeout: until - ContinuousClock.now) else { break }
                for index in queries.indices where queries[index].answer == nil {
                    if let mapped = Stun.mapped(in: datagram.bytes, transaction: queries[index].transaction) {
                        queries[index].answer = mapped
                        break
                    }
                }
            }
        }
        let answers = { (ipv6: Bool) in queries.filter { $0.socket.isIPv6 == ipv6 }.compactMap(\.answer) }
        return Gathering(local: Self.interfaceAddresses(port: port), mapped4: answers(false), mapped6: answers(true))
    }

    /// Sends a STUN binding from each socket every `interval` until cancelled, so a cellular NAT does not drop the mapping while the phone waits for the peer's answer.
    /// Replies are never read here; `punch` skips them as strangers. Resolves once, then O(1) work per tick.
    func keepAlive(every interval: Duration = .seconds(10), servers: [Stun.Server] = Stun.servers) async {
        var targets: [(UDPSocket, HostPort)] = []
        for socket in sockets { for server in servers { if let found = await Self.resolve(server, ipv6: socket.isIPv6) { targets.append((socket, found)) } } }
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: interval, tolerance: .seconds(2))) != nil else { return }
            for (socket, server) in targets { socket.send(Stun.request(transaction: Stun.newTransaction()), to: server) }
        }
    }

    /// RFC 5389 waits 500 ms and doubles; three tries inside `stunTimeout` is enough for a lossy mobile link without keeping a person waiting.
    private static let retransmits: [TimeInterval] = [0, 0.5, 1.5]
    private static let stunTimeout: TimeInterval = 2.5
    private static let resolveTimeout: TimeInterval = 2

    private static func resolve(_ server: Stun.Server, ipv6: Bool) async -> HostPort? {
        try? await firstResult { finish in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                (hints.ai_family, hints.ai_socktype) = (ipv6 ? AF_INET6 : AF_INET, SOCK_DGRAM)
                var found: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(server.host, String(server.port), &hints, &found) == 0, let first = found else { return finish(.success(nil)) }
                defer { freeaddrinfo(found) }
                var storage = sockaddr_storage()
                memcpy(&storage, first.pointee.ai_addr, Int(first.pointee.ai_addrlen))
                finish(.success(UDPSocket.hostPort(storage)))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + resolveTimeout) { finish(.success(nil)) }
        }
    }

    /// The addresses of every interface that is up, by family and not by name. The caller filters them with `HostPort.isRoutable`.
    static func interfaceAddresses(port: UInt16) -> [HostPort] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        let live = UInt32(IFF_UP | IFF_RUNNING)
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
            let item = entry.pointee
            guard item.ifa_flags & live == live, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0, let address = item.ifa_addr else { return nil }
            var storage = sockaddr_storage()
            memcpy(&storage, address, Int(address.pointee.sa_len))
            return UDPSocket.hostPort(storage).map { HostPort(octets: $0.octets, port: port) }
        }
    }

    // MARK: Punching

    /// Sends probes to every usable candidate of `peer` every `Punch.interval` for `window` seconds, answers the ones that arrive, and returns the first address the peer
    /// is heard on both ways, or nil. IPv4 and IPv6 go out together, so the first path to be proven both ways wins and the rest stop with the sockets. `birthday` adds sockets or
    /// ports as `Birthday` describes. Closes the sockets on the way out whatever the result, because the stream needs the port. O(window / interval x (candidates + sockets)).
    func punch(_ peer: PunchInfo, as role: Punch.Role, window: TimeInterval, birthday: Birthday? = nil) async -> Punched? {
        guard peer.isValid else { close(); return nil }
        return await run(Punch.Session(nonce: peer.nonce, role: role, targets: peer.usable), window: window, birthday: birthday)
    }

    func run(_ opening: Punch.Session, window: TimeInterval, birthday: Birthday? = nil) async -> Punched? {
        defer { close() }
        var session = opening
        var focus: HostPort?, spray: [HostPort] = [], sprayed = 0
        switch birthday {
        case .hard(let target)?:
            spares.withLock { $0 = (1..<Birthday.sockets).compactMap { _ in UDPSocket(ipv6: false, port: 0) } }
            focus = target
        case .spray(let hint)?: spray = Birthday.targets(hint)
        case nil: break
        }
        let start = ContinuousClock.now
        for (round, offset) in Punch.schedule(window: window).enumerated() {
            for target in session.targets { send(session.probe(to: target), to: target) }
            if let focus {
                let probe = session.probe(to: focus)
                spares.withLock { $0 }.forEach { $0.send(probe, to: focus) }
            }
            if !spray.isEmpty {
                let probe = session.probe(to: spray[0])
                for index in 0..<Birthday.perRound where sprayed < Birthday.maxPackets {
                    send(probe, to: spray[(round * Birthday.perRound + index) % spray.count])
                    sprayed += 1
                }
            }
            let next = start + .seconds(offset + Punch.interval)
            while ContinuousClock.now < next, !Task.isCancelled {
                guard let (datagram, socket) = await receive(timeout: next - ContinuousClock.now) else { break }
                switch session.receive(datagram.bytes, from: datagram.from) {
                case .ignore: continue
                case .reply: socket.send(session.probe(to: datagram.from), to: datagram.from)
                case .confirmed:
                    for _ in 0..<Punch.tail {
                        socket.send(session.probe(to: datagram.from), to: datagram.from)
                        try? await Task.sleep(for: .seconds(Punch.tailInterval))
                    }
                    return Punched(port: socket.port, remote: datagram.from)
                }
            }
            if Task.isCancelled { return nil }
        }
        return nil
    }

    private func send(_ data: Data, to target: HostPort) {
        sockets.first { $0.isIPv6 == target.isIPv6 }?.send(data, to: target)
    }

    private func receive(timeout: Duration) async -> (Datagram, UDPSocket)? {
        await awaitDatagram(on: sockets + spares.withLock { $0 }, timeout: timeout)
    }
}

enum DirectError: Error, Equatable, Sendable {
    case noSocket, identity, timeout, closed
}
