import Foundation
import Network
import Observation
import os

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

    /// The phones with a finished handshake, over either path.
    public private(set) var peers: [Peer] = []

    /// False when this build cannot put the link secret in iCloud Keychain, so no phone could ever trust this Mac.
    public private(set) var sharesTrust = true

    /// A control message from a phone, already authenticated.
    @ObservationIgnored public var onControl: (Peer, LinkControl) -> Void = { _, _ in }

    @ObservationIgnored private let macID: String
    @ObservationIgnored private let name: String
    @ObservationIgnored private let rendezvous: LinkRendezvous
    /// Made on the first offer, so a Mac nobody offers to never builds one.
    @ObservationIgnored private var direct: DirectHost?
    @ObservationIgnored private var lives: [UUID: Live] = [:]
    @ObservationIgnored private var listener: NWListener?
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
        offers = Task { await pollOffers() }
    }

    public func stop() {
        active = false
        retry?.cancel()
        offers?.cancel()
        sleeper?.cancel()
        listener?.cancel()
        listener = nil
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
        let rank: (Live) -> (Int, Date) = { ($0.peer?.kind == .direct ? 1 : 0, $0.opened) }
        guard let session = lives.values.filter({ $0.peer?.device == device }).max(by: { rank($0) < rank($1) })?.session else { throw LinkError.closed }
        try await session.send(.control(control))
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
        case .waiting(let error): Self.log.error("The link listener is waiting, which Local Network being denied can cause: \(error.localizedDescription, privacy: .public)")
        case .failed:
            listener?.cancel()
            listener = nil
            retryListening()
        default: break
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
                    live.peer = Peer(id: live.id, device: hello.deviceID, name: hello.name, kind: live.direct == nil ? .nearby : .direct)
                    live.beat = beat(live, session)
                    peers = lives.values.compactMap(\.peer)
                case .ping(let n) where live.peer != nil: try await session.send(.pong(n))
                case .pong where live.peer != nil: break
                case .control(let control) where live.peer != nil: if let peer = live.peer { onControl(peer, control) }
                default: throw LinkError.malformed
                }
            }
        }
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
    }

    // MARK: Offers

    /// Reads the offers phones left in iCloud. A push from iCloud (`nudge`) reads at once; otherwise the wait doubles from 30 s to 5 min while nothing arrives, so an idle Mac costs a request every few minutes.
    private func pollOffers() async {
        while !Task.isCancelled {
            if let found = try? await rendezvous.offers(for: macID) {
                quiet = found.isEmpty ? quiet + 1 : 0
                for offer in found { Task { await answer(offer) } }
            } else {
                quiet += 1
            }
            if nudged { nudged = false; continue }
            guard !Task.isCancelled else { return }
            let wait = min(Self.idleOfferPoll * Double(1 << min(quiet, 4)), Self.offerPollCeiling)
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
