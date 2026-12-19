import Foundation
import Network
import Observation
import os

/// The phone's live link to a Mac. It looks for a Mac on the local network, connects, speaks the link protocol and reconnects with backoff until stopped. With no Mac in reach it
/// leaves an offer in iCloud for a direct internet path (`LinkDirectUpgrade`). The app reports when it comes forward or leaves (`foregrounded`), since only then is anyone waiting.
@MainActor @Observable
public final class LinkClient {
    private static let log = Logger(subsystem: "com.katipally.rick", category: "link")
    private static let lastMacKey = "rick.link.lastMac"
    private static let foregroundCap: TimeInterval = 20
    /// A Mac that is back is found sooner in the background by a network change or Bonjour, both of which reset the wait.
    private static let backgroundCap: TimeInterval = 300
    private static let stagger = Duration.milliseconds(250)
    /// With no link for this long the phone starts trying for an internet one; the wait keeps a phone that reaches its Mac within a second from writing anything to iCloud.
    private static let upgradeGrace = Duration.seconds(5)

    public private(set) var state = LinkState.offline {
        didSet {
            reconcileUpgrade()
            if (oldValue == .offline) != (state == .offline) { onReachable?(state != .offline) }
        }
    }
    /// The name the connected Mac gave itself.
    public private(set) var macName: String?
    public var localNetworkDenied: Bool { browser.localNetworkDenied }
    /// Whether the Mac looks awake by its presence record, nil while that is unknown. A Mac known to be asleep is not worth an offer in iCloud; the attempt starts when it wakes.
    @ObservationIgnored public var macAwake: Bool? {
        didSet {
            guard macAwake != oldValue else { return }
            if macAwake == true { upgrade.routeChanged() }
            reconcileUpgrade()
        }
    }
    /// Whether anything needs the direct path: a viewer, remote control or a Mac task in flight. Everything else the link carries also goes through iCloud.
    @ObservationIgnored public var wantsDirect = true {
        didSet { if wantsDirect != oldValue { reconcileUpgrade() } }
    }
    /// Whether the person is looking at the Mac's screen or driving it. What they are watching is worth the direct link even in Low Power Mode; a hot phone still declines it.
    @ObservationIgnored public var userWatching = false {
        didSet { if userWatching != oldValue { reconcileUpgrade() } }
    }
    /// A Mac to try for a direct link before one has been seen nearby. Without it the Mac last connected to is used.
    @ObservationIgnored public var preferredMac: String?
    /// A control message from the Mac, already authenticated.
    @ObservationIgnored public var onControl: (LinkControl) -> Void = { _ in }
    /// Sync records from the Mac (`LinkControl.syncKind`), already authenticated.
    @ObservationIgnored public var onSync: ((Data) -> Void)?
    /// The link to a Mac came up or went down.
    @ObservationIgnored public var onReachable: ((Bool) -> Void)?
    /// A video frame from the Mac, already authenticated. Frames arrive in order on the link.
    @ObservationIgnored public var onMedia: ((MediaFrame) -> Void)?

    @ObservationIgnored private let deviceID: String
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let rendezvous: LinkRendezvous
    @ObservationIgnored private let browser = LinkBrowser()
    @ObservationIgnored public private(set) lazy var upgrade: LinkDirectUpgrade = makeUpgrade()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var online = true
    @ObservationIgnored private var route: String?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var constraints: [any NSObjectProtocol] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var coalesced: [(key: String, control: LinkControl)] = []
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var keepalive: Task<Void, Never>?
    @ObservationIgnored private var grace: Task<Void, Never>?
    @ObservationIgnored private var adopting: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var probing = false
    @ObservationIgnored private var racers: [Task<Void, Never>] = []
    @ObservationIgnored private var winner: Int?
    /// Climbs from 1 s to 20 s in the foreground, where someone is waiting, and to 5 min in the background.
    @ObservationIgnored private var backoff = Backoff(cap: LinkClient.foregroundCap)
    /// When the link up now was accepted. The backoff starts over only once a link has lasted, so a Mac that accepts and drops at once is not retried every second.
    @ObservationIgnored private var linkedAt: ContinuousClock.Instant?

    /// `deviceID` is this phone's id in iCloud sync. `containerID` is the iCloud container the rendezvous records live in. Nothing runs until `start`.
    public init(deviceID: String, deviceName: String, containerID: String) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        rendezvous = LinkRendezvous(containerID: containerID)
    }

    public func start() {
        guard !active else { return }
        active = true
        backoff.reset()
        browser.onChange = { [weak self] in self?.nearbyChanged() }
        if foreground { browser.start() }
        let center = NotificationCenter.default
        constraints = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.reconcileUpgrade() } }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { @Sendable [weak self] path in
            let online = path.status == .satisfied
            // IPv4 gateways tell two Wi-Fi networks on one interface apart; IPv6 ones churn with router advertisements.
            let gateways = path.gateways.compactMap { endpoint -> String? in
                if case .hostPort(.ipv4(let address), _) = endpoint { "\(address)" } else { nil }
            }
            let route = "\(path.availableInterfaces.map(\.name).sorted())\(gateways.sorted())"
            Task { @MainActor in
                self?.pathChanged(online)
                self?.routeChanged(online ? route : "")
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.katipally.rick.link.path"))
        self.monitor = monitor
        launch()
    }

    public func stop() {
        active = false
        monitor?.cancel()
        monitor = nil
        for observer in constraints { NotificationCenter.default.removeObserver(observer) }
        constraints = []
        browser.stop()
        grace?.cancel()
        upgrade.stop()
        halt()
    }

    /// The app came to the front or left it. Browsing runs only in front, and coming forward retries at once if an attempt has already failed, since the wait may be minutes long.
    public func foregrounded(_ front: Bool) {
        foreground = front
        backoff.cap = front ? Self.foregroundCap : Self.backgroundCap
        guard active else { return }
        if front { browser.start() } else { browser.stop() }
        reconcileUpgrade()
        guard front, state == .offline, backoff.attempts > 0 || browser.localNetworkDenied else { return }
        relaunch()
    }

    /// Sends to the Mac over whichever link is up. Throws `.closed` when none is.
    public func send(_ control: LinkControl) async throws {
        guard let session else { throw LinkError.closed }
        try await session.send(.control(control))
    }

    /// Sends `control` once the link has taken the one before it. While that wait lasts, a later call with the same `key` replaces this one, so a flood of pointer moves costs one in flight
    /// and one waiting. Order is kept among coalesced sends but not against `send`: use this for moves only and `send` for buttons and keys. O(keys) per call.
    public func sendCoalesced(_ control: LinkControl, key: String) {
        if let at = coalesced.firstIndex(where: { $0.key == key }) { coalesced[at].control = control } else { coalesced.append((key, control)) }
        guard !draining else { return }
        draining = true
        Task { await drain() }
    }

    private func drain() async {
        defer { draining = false }
        while !coalesced.isEmpty {
            let next = coalesced.removeFirst()
            guard let session else {
                coalesced = []
                return
            }
            await withCheckedContinuation { (taken: CheckedContinuation<Void, Never>) in
                Task { do { try await session.send(.control(next.control)) { taken.resume() } } catch { taken.resume() } }
            }
        }
    }

    /// The connection under the link, which a later lane for video or input rides. Nil while offline.
    public var connection: NWConnection? { session?.link.connection }

    private func makeUpgrade() -> LinkDirectUpgrade {
        LinkDirectUpgrade(
            adopt: { [weak self] stream, mac, kind in
                guard let self else {
                    stream.cancel()
                    return false
                }
                return await adopt(stream, mac: mac, kind: kind)
            },
            mac: { [weak self] in self.flatMap { $0.preferredMac ?? UserDefaults.standard.string(forKey: Self.lastMacKey) } },
            tailnet: { [rendezvous = self.rendezvous] mac in await rendezvous.tailnetEndpoint(of: mac) },
            rendezvous: { [rendezvous = self.rendezvous, deviceID = self.deviceID] offer, mac, wait in try await rendezvous.meet(offer, device: deviceID, mac: mac, timeout: wait) })
    }

    // MARK: Lifecycle

    private func halt() {
        task?.cancel()
        task = nil
        racers.forEach { $0.cancel() }
        racers = []
        keepalive?.cancel()
        session?.close()
        session = nil
        adopting.take()?.resume(returning: false)
        state = .offline
    }

    private func launch() {
        task = Task { await loop() }
    }

    private func relaunch() {
        halt()
        backoff.reset()
        launch()
    }

    private func reconcileUpgrade() {
        grace?.cancel()
        guard active, foreground, state == .offline, online, wantsDirect, macAwake != false, !constrained else { return upgrade.stop() }
        grace = Task {
            try? await Task.sleep(for: Self.upgradeGrace, tolerance: .seconds(1))
            guard !Task.isCancelled, state == .offline else { return }
            upgrade.start()
        }
    }

    /// A hot or Low Power phone does not spend radio and battery on an attempt that may not be needed.
    private var constrained: Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue || (ProcessInfo.processInfo.isLowPowerModeEnabled && !userWatching)
    }

    private func pathChanged(_ now: Bool) {
        guard now != online else { return }
        online = now
        guard active else { return }
        halt()
        if now { backoff.reset(); launch() }
    }

    private func routeChanged(_ now: String) {
        guard !now.isEmpty else { return }
        defer { route = now }
        guard let route, route != now else { return }
        upgrade.routeChanged()
        retryNow()
        verifyLink()
    }

    /// Bonjour found a Mac or lost one. While a direct link carries the phone, the link is left only for a Mac that opens; while there is none, a wait that has grown long is cut short.
    private func nearbyChanged() {
        if state == .direct || state == .tailnet { return preferNearby() }
        retryNow()
    }

    private func retryNow() {
        guard active, state == .offline, backoff.attempts > 2 else { return }
        relaunch()
    }

    private func preferNearby() {
        guard !probing else { return }
        probing = true
        Task {
            defer { probing = false }
            for mac in browser.nearby {
                let probe = Link(to: mac.endpoint)
                defer { probe.close() }
                guard (try? await probe.open()) != nil else { continue }
                guard state == .direct || state == .tailnet else { return }
                return relaunch()
            }
        }
    }

    /// The phone moved networks while linked, and the path staying satisfied hides that a link tied to the old one is dead. A direct stream is pinned to a port and NAT mapping
    /// of the old network, so it goes at once; TCP gets a ping, which a live link answers in a round trip, and 3 seconds is past any cellular one but well short of the keepalive's 40.
    private func verifyLink() {
        guard let session else { return }
        if state == .direct { return relaunch() }
        Task {
            let heard = await session.lastReceived
            try? await session.send(.ping(0))
            try? await Task.sleep(for: .seconds(3))
            guard self.session === session, await session.lastReceived == heard else { return }
            relaunch()
        }
    }

    // MARK: Attempts

    private func loop() async {
        while !Task.isCancelled, active {
            guard online else { return }
            if state != .offline { state = .offline }
            let targets = browser.nearby.preferring(UserDefaults.standard.string(forKey: Self.lastMacKey), by: \.id)
            if targets.isEmpty, browser.localNetworkDenied { return }
            await attempt(targets)
            if Task.isCancelled { return }
            try? await Task.sleep(for: .seconds(backoff.next()))
        }
    }

    /// Starts the Macs `stagger` apart, last-good first; the first to finish the handshake takes the link and cancels the rest. O(n) tasks for n Macs.
    private func attempt(_ targets: [NearbyMac]) async {
        winner = nil
        let racers = targets.enumerated().map { index, mac in Task { await probe(index, mac) } }
        self.racers = racers
        await withTaskCancellationHandler {
            for racer in racers { await racer.value }
        } onCancel: {
            racers.forEach { $0.cancel() }
        }
    }

    private func probe(_ index: Int, _ mac: NearbyMac) async {
        try? await Task.sleep(for: Self.stagger * index)
        if Task.isCancelled { return }
        do { try await run(Link(to: mac.endpoint), mac: mac.id, kind: .nearby, race: index) } catch is CancellationError {} catch {
            Self.log.info("link to a nearby Mac ended: \(String(describing: error), privacy: .public)")
        }
    }

    /// Takes over with a stream the punch or the tailnet dial opened, in place of the attempts at nearby Macs, which go on again when the stream ends. False when the stream ended before the Mac accepted this phone on it.
    func adopt(_ connection: NWConnection, mac: String, kind: LinkKind) async -> Bool {
        guard active, state == .offline else {
            connection.cancel()
            return false
        }
        halt()
        return await withCheckedContinuation { continuation in
            adopting = continuation
            task = Task {
                do { try await run(Link(connection), mac: mac, kind: kind) } catch {
                    Self.log.info("direct link ended: \(String(describing: error), privacy: .public)")
                }
                adopting.take()?.resume(returning: false)
                guard !Task.isCancelled else { return }
                backoff.reset()
                await loop()
            }
        }
    }

    /// One connection from first byte to last. Returns or throws only when the link is gone.
    private func run(_ link: Link, mac: String, kind: LinkKind, race index: Int? = nil) async throws {
        let watchdog = Task { try await Task.sleep(for: .seconds(8)); link.close() }
        defer {
            watchdog.cancel()
            link.close()
        }
        try await link.open()
        guard let keys = try await Task.detached(priority: .utility, operation: { try LinkTrust.phone(mac: mac) }).value else { throw LinkError.notTrusted }
        let handshake = ClientHandshake(linkSecret: keys.secret, macPublicKey: keys.macPublicKey, deviceID: deviceID, name: deviceName)
        link.enqueue(Frame.encode(try Wire.encode(handshake.hello)))
        var decoder = FrameDecoder()
        var first: [Data] = []
        while first.isEmpty { first = try decoder.push(try await link.receive()) }
        try Task.checkCancellation()
        let server: ServerHello
        switch try Wire.decode(HandshakeReply.self, from: first[0]) {
        case .accept(let accepted): server = accepted
        case .reject: throw LinkError.unsupportedVersion
        }
        let session = Session(link: link, channel: try handshake.finish(server), decoder: decoder)
        try await session.send(.hello(Hello(version: linkVersion)))
        try Task.checkCancellation()
        defer {
            session.close()
            if let linkedAt, ContinuousClock.now - linkedAt > .seconds(10) { backoff.reset() }
            linkedAt = nil
            if self.session === session {
                keepalive?.cancel()
                self.session = nil
                state = .offline
            }
        }
        while true {
            for message in try await session.next() {
                switch message {
                case .helloAck(let ack) where self.session == nil:
                    guard ack.macID == mac else { throw LinkError.wrongMac }
                    if let index {
                        guard winner == nil else { throw LinkError.closed }
                        winner = index
                        racers.enumerated().filter { $0.offset != index }.forEach { $0.element.cancel() }
                    }
                    watchdog.cancel()
                    await session.admit()
                    self.session = session
                    macName = ack.macName
                    linkedAt = .now
                    UserDefaults.standard.set(mac, forKey: Self.lastMacKey)
                    state = switch kind {
                    case .nearby: .nearby
                    case .direct: .direct
                    case .tailnet: .tailnet
                    }
                    adopting.take()?.resume(returning: true)
                    startKeepalive(session)
                case .ping(let n): try await session.send(.pong(n))
                case .pong: break
                case .control(let control) where self.session === session:
                    if control.kind == LinkControl.syncKind { onSync?(control.body) } else { onControl(control) }
                case .media(let frame) where self.session === session: onMedia?(frame)
                default: throw LinkError.malformed
                }
            }
        }
    }

    /// The Mac drops a phone silent for 45 seconds, so ping often enough to notice a dead link before then.
    private func startKeepalive(_ session: Session) {
        keepalive?.cancel()
        keepalive = Task {
            var n: UInt64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15), tolerance: .seconds(3))
                if Task.isCancelled { return }
                if Date().timeIntervalSince(await session.lastReceived) > 40 { return session.close() }
                n += 1
                try? await session.send(.ping(n))
            }
        }
    }
}

/// Waits between reconnect attempts: doubles from `base` up to `cap`, spread by `jitter` so phones do not reconnect in step.
struct Backoff: Sendable {
    let base: TimeInterval
    var cap: TimeInterval
    private(set) var attempts = 0

    init(base: TimeInterval = 1, cap: TimeInterval = 30) {
        self.base = base
        self.cap = cap
    }

    mutating func next(jitter: Double = .random(in: 0.8...1.2)) -> TimeInterval {
        let wait = min(cap, base * Double(1 << min(attempts, 16)))
        attempts += 1
        return wait * jitter
    }

    mutating func reset() { attempts = 0 }
}

private extension Array {
    /// The element whose `key` matches goes first (the Mac that worked last time), the rest keep their order. O(n).
    func preferring(_ key: String?, by id: (Element) -> String) -> [Element] {
        guard let key, let at = firstIndex(where: { id($0) == key }), at != startIndex else { return self }
        var ordered = self
        ordered.insert(ordered.remove(at: at), at: 0)
        return ordered
    }
}
