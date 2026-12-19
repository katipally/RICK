import Foundation
import Network
import Observation
import os
import RHome

/// The Mac's end of the phone link. It advertises `_rick._tcp` for phones on the same network and answers the offers phones leave in iCloud for a direct path. Both arrive as one connection;
/// nothing a phone sends is believed until its first sealed message opens, which only a holder of the Mac's key and the account's link secret can make.
@MainActor @Observable
public final class LinkHost {
    public struct Peer: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let device: String
        public let name: String
        public let kind: LinkKind
    }

    /// One connection, from accept to close.
    private final class Live {
        let id = UUID()
        let link: Link
        let direct: DirectListener?
        let opened = Date()
        var peer: Peer?
        var session: Session?
        var task: Task<Void, Never>?
        var beat: Task<Void, Never>?

        init(link: Link, direct: DirectListener?) { (self.link, self.direct) = (link, direct) }
    }

    nonisolated static let service = "_rick._tcp"
    private static let log = Logger(subsystem: "com.katipally.rick", category: "link")
    private static let authResetGap = Duration.seconds(30)
    private static let maxLinks = 16
    private static let maxUnauthenticated = 8
    private static let handshakeSeconds: TimeInterval = 10
    private static let silenceSeconds: TimeInterval = 45
    private static let idleOfferPoll: TimeInterval = 30, offerPollCeiling: TimeInterval = 300
    /// A phone waits 45 s for an answer, so a Mac that is not pushed reads often enough to give one in time.
    private static let unpushedOfferPoll: TimeInterval = 8

    /// The phones with a finished handshake, over either path.
    public private(set) var peers: [Peer] = [] {
        didSet { if oldValue.isEmpty != peers.isEmpty { onReachable?(!peers.isEmpty) } }
    }

    /// False when this build cannot put the link secret in iCloud Keychain, so no phone could ever trust this Mac.
    public private(set) var sharesTrust = true

    /// The Tailscale address phones are told to dial, once it is in iCloud. Nil with no tailnet on this Mac, or while iCloud has not taken it.
    public private(set) var tailnet: String?

    /// A control message from a phone, already authenticated.
    @ObservationIgnored public var onControl: (Peer, LinkControl) -> Void = { _, _ in }

    /// Sync records from a phone (`LinkControl.syncKind`), already authenticated.
    @ObservationIgnored public var onSync: ((Data) -> Void)?

    /// The first phone linked, or the last one left.
    @ObservationIgnored public var onReachable: ((Bool) -> Void)?

    /// Offers are read this often while iCloud pushes do not reach this Mac, since nothing else tells it an offer is waiting. Set by the app from the push registration.
    public var pushUnreliable = false {
        didSet { if pushUnreliable, !oldValue { sleeper?.cancel() } }
    }

    /// A phone's video fell behind and a delta frame was dropped, so the stream cannot continue until a keyframe: force an IDR. Once per episode, with the phone's device id.
    @ObservationIgnored public var onMediaDrop: ((String) -> Void)?

    @ObservationIgnored private let macID: String
    @ObservationIgnored private let name: String
    @ObservationIgnored private let rendezvous: LinkRendezvous
    /// Made on the first offer, so a Mac nobody offers to never builds one.
    @ObservationIgnored private var direct: DirectHost?
    @ObservationIgnored private var lives: [UUID: Live] = [:]
    @ObservationIgnored private var media: [String: MediaSlot] = [:]
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var paths: NWPathMonitor?
    /// The tailnet endpoint last handed to iCloud, kept while that is in flight so a path change does not write it twice. Reset when the write fails.
    @ObservationIgnored private var advertised: HostPort?
    @ObservationIgnored private var publishing: Task<Void, Never>?
    @ObservationIgnored private var keys: Task<LinkTrust.Mac, any Error>?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var offers: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var quiet = 0
    @ObservationIgnored private var nudged = false
    @ObservationIgnored private var lastKeyReset: ContinuousClock.Instant?

    /// `macID` is this Mac's id in iCloud sync, which a phone also finds in its Bonjour record. `containerID` is the iCloud container the rendezvous records live in.
    public init(macID: String, name: String, containerID: String) {
        self.macID = macID
        self.name = name
        rendezvous = LinkRendezvous(containerID: containerID)
    }

    public func start() {
        guard !active else { return }
        active = true
        // The key and secret are made now so iCloud Keychain has them out before a phone first asks.
        Task { _ = try? await provisioned() }
        listen()
        let paths = NWPathMonitor()
        paths.pathUpdateHandler = { [weak self] _ in Task { @MainActor in self?.advertiseTailnet() } }
        paths.start(queue: DispatchQueue(label: "com.katipally.rick.link.path"))
        self.paths = paths
        // Without the CloudKit entitlement only the local network path works, so no offer is ever read.
        if CloudKitEntitlement.isGranted { offers = Task { await pollOffers() } }
    }

    public func stop() {
        active = false
        retry?.cancel()
        offers?.cancel()
        sleeper?.cancel()
        listener?.cancel()
        listener = nil
        paths?.cancel()
        paths = nil
        advertiseTailnet()
        direct?.shutdown()
        direct = nil
        lives.values.forEach(close)
    }

    /// Makes a new secret and key and drops every phone. Phones trust the new ones on their own once iCloud Keychain has delivered them, and retry until then.
    public func resetTrust() async throws {
        keys = Task.detached(priority: .utility) { [macID] in try LinkTrust.provision(mac: macID, rotating: true) }
        _ = try await provisioned()
        lives.values.forEach(close)
    }

    /// iCloud has news: a phone may have left an offer. The wait between reads starts over.
    public func nudge() {
        quiet = 0
        nudged = true
        sleeper?.cancel()
    }

    /// Sends to the phone `device` over its direct connection if it has one, else its newest. Throws `.closed` when it has none. O(links).
    public func send(_ control: LinkControl, to device: String) async throws {
        guard let session = session(for: device) else { throw LinkError.closed }
        try await session.send(.control(control))
    }

    /// Sends to every linked phone, once per phone. True when at least one took it. O(links).
    public func broadcast(_ control: LinkControl) async -> Bool {
        var sent = false
        for device in Set(peers.map(\.device)) { if (try? await send(control, to: device)) != nil { sent = true } }
        return sent
    }

    /// Sends a video frame to `device`, newest wins: one frame goes out at a time and a newer one replaces the one waiting (`MediaSlot`). Controls never queue behind more than the one frame
    /// already handed to the network, because the next frame is only handed over once the last was taken.
    /// A frame too big for one sealed link frame is dropped like a lost one, and the governor steps the video down when drops keep coming.
    public func sendMedia(_ frame: MediaFrame, to device: String) {
        guard frame.wireSize <= Frame.limit - SecureChannel.overhead else {
            media[device, default: MediaSlot()].reject()
            onMediaDrop?(device)
            return
        }
        let outcome = media[device, default: MediaSlot()].offer(frame)
        if outcome.needsKeyframe { onMediaDrop?(device) }
        if let frame = outcome.send { transmit(frame, to: device) }
    }

    /// Frames dropped for `device` since the Mac started: a frame replaced while waiting, or a delta frame refused while a keyframe was needed.
    public func mediaDrops(for device: String) -> Int { media[device]?.drops ?? 0 }

    /// The path a lane for datagrams would replace: it would send `frame.wire()` unreliably on the QUIC connection and skip the slot's in-flight wait.
    private func transmit(_ frame: MediaFrame, to device: String) {
        guard let session = session(for: device) else {
            media[device]?.disconnect()
            onMediaDrop?(device)
            return
        }
        let taken: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.mediaTaken(by: device) } }
        Task {
            do { try await session.send(.media(frame), completion: taken) } catch { taken() }
        }
    }

    private func mediaTaken(by device: String) {
        if let next = media[device]?.sent() { transmit(next, to: device) }
    }

    /// The phone's direct connection if it has one, else its newest.
    private func session(for device: String) -> Session? {
        let rank: (Live) -> (Int, Date) = { ($0.peer?.kind == .direct ? 1 : 0, $0.opened) }
        return lives.values.filter { $0.peer?.device == device }.max(by: { rank($0) < rank($1) })?.session
    }

    // MARK: Listening

    private func listen() {
        listener?.cancel()
        listener = nil
        do {
            let listener = try NWListener(using: Link.tcp(), on: .any)
            listener.service = NWListener.Service(name: name, type: Self.service, txtRecord: NWTXTRecord(["id": macID]))
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated { if let listener, listener === self?.listener { self?.listenerChanged(state) } }
            }
            listener.newConnectionHandler = { [weak self] connection in MainActor.assumeIsolated { self?.accept(connection) } }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            retryListening()
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready: advertiseTailnet()
        case .waiting(let error): Self.log.error("The link listener is waiting, which Local Network being denied can cause: \(error.localizedDescription, privacy: .public)")
        case .failed:
            listener?.cancel()
            listener = nil
            retryListening()
        default: break
        }
    }

    /// Tells phones where this Mac answers on the tailnet, and takes it back when the tailnet or the listener goes away. A Mac with no tailnet writes nothing. The listener already takes
    /// every interface, so the tunnel's address needs only the port it bound.
    private func advertiseTailnet() {
        let want = listener?.port.flatMap { port in Tailnet.address().flatMap { HostPort(octets: $0, port: port.rawValue) } }
        guard want != advertised, CloudKitEntitlement.isGranted else { return }
        advertised = want
        let previous = publishing
        publishing = Task { [rendezvous, macID] in
            await previous?.value
            do {
                try await rendezvous.publishTailnet(want, mac: macID)
                if advertised == want { tailnet = want?.host }
            } catch {
                if advertised == want { advertised = nil }
            }
        }
    }

    private func retryListening() {
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.active else { return }
            self.listen()
        }
    }

    /// `direct` is the listener under a stream the punch opened, which lives as long as the link does.
    private func accept(_ connection: NWConnection, direct: DirectListener? = nil) {
        let unauthenticated = lives.values.filter { $0.peer == nil }
        if unauthenticated.count >= Self.maxUnauthenticated, let oldest = unauthenticated.min(by: { $0.opened < $1.opened }) { close(oldest) }
        guard active, lives.count < Self.maxLinks else {
            direct?.cancel()
            return connection.cancel()
        }
        let live = Live(link: Link(connection), direct: direct)
        lives[live.id] = live
        live.task = Task { await serve(live) }
    }

    // MARK: Connections

    /// Reads, or on first use makes, the secret and key. One task serves every caller, so two phones arriving together cannot each make a secret.
    private func provisioned() async throws -> LinkTrust.Mac {
        let task = keys ?? Task.detached(priority: .utility) { [macID] in try LinkTrust.provision(mac: macID) }
        keys = task
        do {
            let trust = try await task.value
            if sharesTrust != trust.syncs {
                sharesTrust = trust.syncs
                if !trust.syncs { Self.log.error("The link secret is kept on this Mac only: this build has no iCloud Keychain sharing, so no iPhone can trust this Mac.") }
            }
            return trust
        } catch {
            keys = nil
            throw error
        }
    }

    private func serve(_ live: Live) async {
        defer { close(live) }
        let watchdog = Task { try await Task.sleep(for: .seconds(Self.handshakeSeconds)); live.link.close() }
        defer { watchdog.cancel() }
        do {
            try await live.link.open()
            var decoder = FrameDecoder()
            var first: [Data] = []
            while first.isEmpty { first = try decoder.push(try await live.link.receive()) }
            let hello = try Wire.decode(ClientHello.self, from: first[0])
            let trust = try await provisioned()
            let accepted: (reply: ServerHello, channel: SecureChannel)
            do { accepted = try ServerHandshake.accept(hello, mac: trust.identity, linkSecret: trust.secret) } catch LinkError.unsupportedVersion {
                return live.link.enqueue(Frame.encode(try Wire.encode(HandshakeReply.reject(.unsupportedVersion))))
            }
            live.link.enqueue(Frame.encode(try Wire.encode(HandshakeReply.accept(accepted.reply))))
            let session = Session(link: live.link, channel: accepted.channel, decoder: decoder)
            live.session = session
            try await converse(live, session, hello: hello, watchdog: watchdog)
        } catch LinkError.authentication {
            // The secret may have changed in iCloud since it was read. A phone with a wrong secret retries, so this is at most every `authResetGap`, not each time.
            if lastKeyReset.map({ ContinuousClock.now - $0 > Self.authResetGap }) ?? true {
                keys = nil
                lastKeyReset = .now
            }
        } catch {}
    }

    private func converse(_ live: Live, _ session: Session, hello: ClientHello, watchdog: Task<Void, any Error>) async throws {
        while true {
            for message in try await session.next() {
                switch message {
                case .hello(let greeting) where live.peer == nil:
                    guard greeting.version == hello.version else { throw LinkError.malformed }
                    watchdog.cancel()
                    await session.admit()
                    try await session.send(.helloAck(HelloAck(macID: macID, macName: name, version: linkVersion)))
                    live.peer = Peer(id: live.id, device: hello.deviceID, name: hello.name, kind: kind(of: live))
                    live.beat = beat(live, session)
                    peers = lives.values.compactMap(\.peer)
                case .ping(let n) where live.peer != nil: try await session.send(.pong(n))
                case .pong where live.peer != nil: break
                case .control(let control) where live.peer != nil:
                    if control.kind == LinkControl.syncKind { onSync?(control.body) } else if let peer = live.peer { onControl(peer, control) }
                default: throw LinkError.malformed
                }
            }
        }
    }

    private func kind(of live: Live) -> LinkKind {
        if live.direct != nil { return .direct }
        return Tailnet.contains(live.link.connection.currentPath?.remoteEndpoint) ? .tailnet : .nearby
    }

    /// Every fifteen seconds a ping; a phone silent for `silenceSeconds` is dropped.
    private func beat(_ live: Live, _ session: Session) -> Task<Void, Never> {
        Task { [weak self] in
            var ticks: UInt64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
                guard !Task.isCancelled else { return }
                if Date().timeIntervalSince(await session.lastReceived) > Self.silenceSeconds {
                    self?.close(live)
                    return
                }
                ticks += 1
                if ticks % 3 == 0 { try? await session.send(.ping(ticks)) }
            }
        }
    }

    private func close(_ live: Live) {
        guard lives.removeValue(forKey: live.id) != nil else { return }
        live.task?.cancel()
        live.beat?.cancel()
        live.link.close()
        live.direct?.cancel()
        peers = lives.values.compactMap(\.peer)
        if let device = live.peer?.device, session(for: device) == nil, media[device] != nil {
            media[device]?.disconnect()
            onMediaDrop?(device)
        }
    }

    // MARK: Offers

    /// Reads the offers phones left in iCloud. A push from iCloud (`nudge`) reads at once; otherwise the wait doubles from 30 s to 5 min while nothing arrives, so an idle Mac costs a request every few minutes.
    private func pollOffers() async {
        while !Task.isCancelled {
            advertiseTailnet()
            if let found = try? await rendezvous.offers(for: macID) {
                quiet = found.isEmpty ? quiet + 1 : 0
                for offer in found { Task { await answer(offer) } }
            } else {
                quiet += 1
            }
            if nudged { nudged = false; continue }
            guard !Task.isCancelled else { return }
            let wait = pushUnreliable ? Self.unpushedOfferPoll : min(Self.idleOfferPoll * Double(1 << min(quiet, 4)), Self.offerPollCeiling)
            let sleeper = Task<Void, Never> { try? await Task.sleep(for: .seconds(wait)) }
            self.sleeper = sleeper
            await sleeper.value
            nudged = false
        }
    }

    private func answer(_ offer: LinkRendezvous.Offer) async {
        guard active else { return }
        let host = direct ?? DirectHost { [weak self] connection, listener in self?.accept(connection, direct: listener) }
        direct = host
        guard let reply = await host.answer(offer.info, from: offer.device) else { return }
        try? await rendezvous.answer(reply, to: offer.device, from: macID)
    }
}
