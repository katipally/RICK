import Foundation
import Network
import os
import RChat
import RCore
import RLink

/// Where paired phones connect, over the local network. This is a second, separate door: the engine's Unix socket is never exposed, and a phone gets only the
/// commands in `LinkCommand`, run as this link's device. Nothing a phone sends is believed until its first sealed message opens, which only a holder of the Mac's key and
/// either its own paired key or the one-time code can do. Every fresh session derives new keys from fresh ephemerals on both sides, so a recording of one cannot be replayed.
public final class LinkServer: @unchecked Sendable {
    public enum Status: Equatable, Sendable { case off, starting, listening(UInt16), failed(String) }

    static let maxLinks = 16, maxUnauthenticated = 8, handshakeSeconds = 10.0, silenceSeconds = 45.0, maxPending = 256
    /// A phone that asks to stay awake gets this much; it asks again to extend.
    static let phoneStayAwake = 8 * 3600
    /// A phone watches this long, then the Mac stops the capture unless the phone asked again. Screen Recording is checked on every `tick`.
    static let watchLimit = 10.0 * 60
    static let service = "_rick._tcp"

    let backend: any EngineBackend
    let store: LinkStore
    let identity: Identity
    let macName: String
    let mentions: @Sendable (String) async -> [LinkMention]
    let screen: (any ScreenSource)?
    private let now: @Sendable () -> Date
    private let advertise: Bool
    let queue = DispatchQueue(label: "com.rick.link")
    // Confined to `queue`.
    private var listener: NWListener?
    private var links: [ObjectIdentifier: LinkSession] = [:]
    private var offer: PairingOffer?
    private var beat: DispatchSourceTimer?
    private var current = Status.off
    private var ticks = 0
    private var capturing = false
    private var starting: CheckedContinuation<UInt16, Error>?

    init(backend: any EngineBackend, store: LinkStore, identity: Identity, macName: String, advertise: Bool, mentions: @escaping @Sendable (String) async -> [LinkMention], screen: (any ScreenSource)? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        self.backend = backend; self.store = store; self.identity = identity; self.macName = macName; self.advertise = advertise; self.mentions = mentions; self.screen = screen; self.now = now
    }

    public var status: Status { queue.sync { current } }
    public var connectedDevices: Set<UUID> { queue.sync { Set(links.values.compactMap { $0.isReady ? $0.device?.id : nil }) } }

    /// Starts listening on `port` (0 lets the system choose) and returns the port it got. Throws when it cannot.
    func start(port: UInt16 = 0) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { done in
            queue.async { [self] in
                guard listener == nil else { if case .listening(let bound) = current { done.resume(returning: bound) } else { done.resume(throwing: EngineError(.unavailable, "The phone link is already starting.")) }; return }
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                tcp.enableKeepalive = true
                tcp.keepaliveIdle = 30
                let parameters = NWParameters(tls: nil, tcp: tcp)
                parameters.allowLocalEndpointReuse = true
                let listener: NWListener
                do { listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any) } catch { return done.resume(throwing: error) }
                if advertise { listener.service = NWListener.Service(name: macName, type: Self.service, txtRecord: NWTXTRecord(["id": store.macID.uuidString])) }
                current = .starting
                starting = done
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, listener === self.listener else { return }
                    switch state {
                    case .ready:
                        let bound = listener.port?.rawValue ?? 0
                        current = .listening(bound)
                        starting.take()?.resume(returning: bound)
                    case .failed(let error), .waiting(let error):
                        current = .failed(error.localizedDescription)
                        if let waiting = starting.take() { listener.cancel(); self.listener = nil; waiting.resume(throwing: EngineError(.unavailable, "The phone link could not listen: \(error.localizedDescription)")) }
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                self.listener = listener
                listener.start(queue: queue)
            }
        }
    }

    func stop() {
        queue.sync {
            beat?.cancel(); beat = nil
            listener?.cancel(); listener = nil
            offer = nil
            links.values.forEach { $0.close() }
            links = [:]
            current = .off
        }
    }

    /// A one-time code for a first meeting, good for five minutes, as a `rick://pair/...` link. Replaces an earlier open one.
    func openPairing() throws -> String {
        try queue.sync {
            guard case .listening(let port) = current else { throw EngineError(.unavailable, "The phone link is not listening yet.") }
            let addresses = Interfaces.lan() + Interfaces.tailscale()
            guard !addresses.isEmpty else { throw EngineError(.unavailable, "This Mac has no network address a phone can reach. Join Wi-Fi or Ethernet first.") }
            let fresh = PairingOffer()
            offer = fresh
            return PairingPayload(macID: store.macID, macPublicKey: identity.publicKey, endpoints: addresses.map { Endpoint(host: $0.address, port: port, kind: $0.kind) }, offer: fresh).link
        }
    }

    var openOffer: PairingOffer? { offer.flatMap { $0.isOpen() ? $0 : nil } }
    func pairingFailed() { if offer != nil { offer?.recordFailure() } }

    /// Consumes the code the phone proved it holds, so one code brings in one phone. Nil when the code was spent or replaced meanwhile, or the id is taken by another key.
    func completePairing(secret: Data, id: UUID, key: Data, name: String) -> PairedDevice? {
        guard let open = openOffer, open.secret == secret else { return nil }
        guard let device = store.update({ $0.register(id: id, name: String(name.prefix(128)), publicKey: key) }) else { return nil }
        offer = nil
        return device
    }

    /// Disconnects a phone and forgets it: its key no longer opens a session.
    func revoke(_ id: UUID) {
        store.update { $0.revoke(id) }
        queue.async { [self] in links.values.filter { $0.device?.id == id }.forEach { $0.close() } }
    }

    func linkClosed(_ link: LinkSession) {
        links.removeValue(forKey: ObjectIdentifier(link))
        if links.isEmpty { beat?.cancel(); beat = nil }
        link.watchEnds = nil
        stopScreenIfUnwatched()
    }

    /// Turns one phone's screen view on or off. Capture runs while at least one phone watches, and never starts without the permission the Mac already holds.
    /// On while it runs renews that phone's time limit.
    func watch(_ link: LinkSession, _ on: Bool) async -> ScreenState {
        guard on else { queue.async { link.watchEnds = nil; self.stopScreenIfUnwatched() }; return .off }
        guard let screen else { return .unavailable }
        guard screen.access() else { return .needsPermission }
        let running: Bool = await withCheckedContinuation { done in queue.async { link.watchEnds = self.now().addingTimeInterval(Self.watchLimit); let was = self.capturing; self.capturing = true; done.resume(returning: was) } }
        if running { return .on }
        do {
            try await screen.start({ [weak self] frame in self?.queue.async { self?.links.values.forEach { $0.show(frame) } } },
                                   canTake: { [weak self] in self?.queue.sync { self?.links.values.contains { $0.canShow } ?? false } ?? false },
                                   onEnd: { [weak self] in self?.queue.async { self?.endScreens(.unavailable) } })
            queue.async { self.stopScreenIfUnwatched() }
            return .on
        } catch {
            queue.async { link.watchEnds = nil; self.capturing = false }
            return .unavailable
        }
    }

    /// Tells every watching phone `match` picks why its screen stopped, then stops the capture if nobody is left.
    private func endScreens(_ why: ScreenState, where match: (LinkSession) -> Bool = { _ in true }) {
        links.values.filter { $0.watching && match($0) }.forEach { $0.endScreen(why) }
        stopScreenIfUnwatched()
    }

    private func stopScreenIfUnwatched() {
        guard capturing, !links.values.contains(where: \.watching), let screen else { return }
        capturing = false
        Task { await screen.stop() }
    }

    /// A stream that arrived by another road than the listener, such as a direct meeting. It gets the same session and the same handshake. `release` runs when the session ends.
    func adopt(_ connection: NWConnection, release: @escaping @Sendable () -> Void) {
        queue.async { [self] in accept(connection, release: release) }
    }

    private func accept(_ connection: NWConnection, release: @escaping @Sendable () -> Void = {}) {
        let waiting = links.values.filter { !$0.isReady }
        if waiting.count >= Self.maxUnauthenticated { waiting.min { $0.opened < $1.opened }?.close() }
        guard listener != nil, links.count < Self.maxLinks else { connection.cancel(); return release() }
        let link = LinkSession(connection: connection, server: self, release: release)
        links[ObjectIdentifier(link)] = link
        link.start()
        armBeat()
    }

    /// The tick serves open links (heartbeats, handshake and screen limits), so it runs only while one exists: an idle Mac with no phone connected has no timer.
    private func armBeat() {
        guard beat == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        beat = timer
    }

    func tick() {
        ticks += 1
        links.values.forEach { $0.beat(ticks) }
        guard capturing else { return }
        if screen?.access() == false { return endScreens(.needsPermission) }
        let at = now()
        endScreens(.timedOut) { ($0.watchEnds ?? .distantFuture) <= at }
    }
}

enum Interfaces {
    struct Found { let address: String, kind: Endpoint.Kind }

    /// IPv4 addresses of the Wi-Fi and Ethernet interfaces, without loopback and link-local ones.
    static func lan() -> [Found] { scan(prefix: "en") { $0 >> 16 != 0xA9FE }.map { Found(address: $0, kind: .lan) } }

    /// The tailnet address: Tailscale puts a 100.64.0.0/10 address on a `utun` interface only while it is connected.
    static func tailscale() -> [Found] { scan(prefix: "utun") { $0 >> 22 == 0x191 }.map { Found(address: $0, kind: .tailscale) } }

    private static func scan(prefix: String, accept: (UInt32) -> Bool) -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        let up = UInt32(IFF_UP | IFF_RUNNING)
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry -> String? in
            let item = entry.pointee
            guard item.ifa_flags & up == up, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0, let address = item.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  String(cString: item.ifa_name).hasPrefix(prefix) else { return nil }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            return accept(ip) ? (0..<4).map { String(ip >> UInt32(24 - 8 * $0) & 0xFF) }.joined(separator: ".") : nil
        }
    }
}

private extension Optional {
    mutating func take() -> Wrapped? { defer { self = nil }; return self }
}
