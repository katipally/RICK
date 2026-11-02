import Foundation
import Network
import RCore
import RLink

/// One phone's connection, confined to the server's queue. Before the handshake finishes it speaks only a small plain hello; after, every frame is sealed.
final class LinkSession: @unchecked Sendable {
    private static let maxInFlight = 32, maxStreams = 8

    private let connection: NWConnection
    private let server: LinkServer
    /// Ends whatever else keeps this connection's road open, once the session is over.
    private let release: @Sendable () -> Void
    let opened = Date()
    private(set) var device: PairedDevice?
    var isReady: Bool { ready && !closed }
    private var decoder = FrameDecoder()
    private var channel: SecureChannel?
    private var hello: ClientHello?
    /// The code a first-meeting phone proved it holds, so `completePairing` spends that one.
    private var secret: Data?
    private var ready = false, closed = false, rejected = false
    /// Set on the server's queue: when this phone's screen view runs out unless it asks again. Nil while it is not watching.
    var watchEnds: Date?
    var watching: Bool { watchEnds != nil }
    private var pending = 0, inFlight = 0
    private var lastHeard = Date()
    private var streams: [Int: Task<Void, Never>] = [:]

    init(connection: NWConnection, server: LinkServer, release: @escaping @Sendable () -> Void = {}) { self.connection = connection; self.server = server; self.release = release }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            if case .failed = state { close() } else if case .cancelled = state { close() }
        }
        connection.start(queue: server.queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        streams.values.forEach { $0.cancel() }
        streams = [:]
        connection.cancel()
        release()
        server.linkClosed(self)
    }

    /// Every fifteen seconds a ping; a phone silent for 45, or one that never finishes the handshake in 10, is dropped.
    func beat(_ ticks: Int) {
        let now = Date()
        if !ready { if now.timeIntervalSince(opened) > LinkServer.handshakeSeconds { close() }; return }
        if now.timeIntervalSince(lastHeard) > LinkServer.silenceSeconds { return close() }
        if ticks % 3 == 0 { send(.ping(UInt64(now.timeIntervalSince1970))) }
    }

    // MARK: Receiving

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [self] data, _, finished, error in
            guard !closed else { return }
            if let data {
                do { try consume(data) } catch { return close() }
            }
            if finished || error != nil { close() } else { receive() }
        }
    }

    private func consume(_ data: Data) throws {
        for frame in try decoder.push(data) {
            guard !closed, !rejected else { return }
            if channel == nil { try accept(frame) } else { try handle(frame) }
        }
    }

    private func accept(_ frame: Data) throws {
        let hello = try LinkJSON.decode(ClientHello.self, from: frame)
        let trust: ServerHandshake.Trust
        switch hello.mode {
        case .paired:
            guard let known = server.store.device(hello.deviceID) else { return reject(.unknownDevice) }
            trust = .paired(devicePublicKey: known.publicKey)
        case .pairing:
            guard let offer = server.openOffer else { return reject(.pairingClosed) }
            secret = offer.secret
            trust = .pairing(secret: offer.secret)
        }
        do {
            let (reply, channel) = try ServerHandshake.accept(hello, mac: server.identity, trust: trust)
            self.channel = channel
            self.hello = hello
            sendPlain(.accept(reply))
        } catch LinkError.unsupportedVersion {
            reject(.unsupportedVersion)
        }
    }

    private func handle(_ frame: Data) throws {
        let plain: Data
        do { plain = try channel?.open(frame) ?? Data() } catch {
            if !ready, hello?.mode == .pairing { server.pairingFailed() }
            throw error
        }
        lastHeard = Date()
        let message = try LinkJSON.decode(ClientMessage.self, from: plain)
        if ready { try dispatch(message) } else { try authenticate(message) }
    }

    /// The first sealed message is the proof: it opened, so the phone holds the keys. Only now does a new phone join the book.
    private func authenticate(_ message: ClientMessage) throws {
        guard case .hello(let version) = message, version == protocolVersion, let hello else { throw LinkError.malformed }
        if hello.mode == .paired { device = server.store.device(hello.deviceID) }
        else if let secret { device = server.completePairing(secret: secret, id: hello.deviceID, key: hello.devicePublicKey, name: hello.name) }
        guard device?.publicKey == hello.devicePublicKey else { throw LinkError.untrusted }
        ready = true
        decoder.maxLength = Framing.limit
        send(.helloAck(macID: server.store.macID, macName: server.macName))
    }

    private func dispatch(_ message: ClientMessage) throws {
        switch message {
        case .hello: throw LinkError.malformed
        case .ping(let n): send(.pong(n))
        case .pong: break
        case .cancel(let id): streams.removeValue(forKey: id)?.cancel()
        case .request(let id, let command): run(id, command)
        }
    }

    private func run(_ id: Int, _ command: LinkCommand) {
        guard let device else { return }
        if case .subscribe(let task, let since) = command { return subscribe(id, task: task, since: since) }
        if case .screen(let on) = command {
            Task { [self] in let state = await server.watch(self, on); server.queue.async { [self] in send(.ok(id: id, reply: .screen(state))) } }
            return
        }
        guard inFlight < Self.maxInFlight else { send(.failure(id: id, code: .usage, message: "Too many requests at once.")); return }
        inFlight += 1
        Task { [self] in
            let message: ServerMessage
            do { message = .ok(id: id, reply: try await LinkBridge.perform(command, from: device, backend: server.backend, store: server.store, mentions: server.mentions)) } catch { message = Self.failure(id, error) }
            server.queue.async { [self] in inFlight -= 1; send(message) }
        }
    }

    private func subscribe(_ id: Int, task: TaskID?, since: UInt64) {
        guard streams[id] == nil, streams.count < Self.maxStreams else { send(.failure(id: id, code: .usage, message: "Too many streams open.")); return }
        streams[id] = Task { [self] in
            do {
                let subscription = try await server.backend.subscribe(task: task, since: since)
                server.queue.async { [self] in send(.ok(id: id, reply: .subscribed(truncated: subscription.truncated))) }
                for await envelope in subscription.events {
                    guard await onQueue({ self.deliver(id, envelope) }) else { return }
                }
                if !Task.isCancelled { server.queue.async { [self] in finish(id, .overrun) } }
            } catch { server.queue.async { [self] in send(Self.failure(id, error)) } }
        }
    }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in server.queue.async { done.resume(returning: body()) } }
    }

    /// False ends the stream: the link closed, the phone cancelled, or it fell too far behind to be worth buffering for.
    private func deliver(_ id: Int, _ envelope: EventEnvelope) -> Bool {
        guard !closed, streams[id] != nil else { return false }
        guard pending <= LinkServer.maxPending else { finish(id, .overrun); return false }
        if !send(.event(id: id, envelope: envelope)) {
            send(.event(id: id, envelope: EventEnvelope(seq: envelope.seq, taskID: envelope.taskID, turnID: envelope.turnID, at: envelope.at, event: .notice(text: "An event was too large for the phone link and was skipped."))))
        }
        return true
    }

    /// A frame is a picture of now, so one that finds the link busy is dropped instead of queued behind approvals and replies.
    var canShow: Bool { watching && isReady && pending <= 1 }

    func show(_ frame: ScreenFrame) {
        guard canShow else { return }
        send(.frame(frame))
    }

    func endScreen(_ why: ScreenState) {
        watchEnds = nil
        send(.screenEnded(why))
    }

    private func finish(_ id: Int, _ reason: StreamEnd) {
        guard streams.removeValue(forKey: id) != nil else { return }
        send(.end(id: id, reason: reason))
    }

    private static func failure(_ id: Int, _ error: Error) -> ServerMessage {
        if let error = error as? EngineError { return .failure(id: id, code: LinkErrorCode(rawValue: error.code.rawValue) ?? .internalError, message: error.message) }
        return .failure(id: id, code: .internalError, message: error.localizedDescription)
    }

    // MARK: Sending

    @discardableResult
    private func send(_ message: ServerMessage) -> Bool {
        guard !closed, let payload = try? LinkJSON.encode(message), let sealed = try? channel?.seal(payload), sealed.count <= Framing.limit else { return false }
        write(Framing.encode(sealed))
        return true
    }

    private func sendPlain(_ reply: HandshakeReply, thenClose: Bool = false) {
        guard let payload = try? LinkJSON.encode(reply) else { return }
        write(Framing.encode(payload), thenClose: thenClose)
    }

    private func reject(_ reason: HandshakeReply.Reason) {
        rejected = true
        sendPlain(.reject(reason), thenClose: true)
    }

    private func write(_ data: Data, thenClose: Bool = false) {
        pending += 1
        connection.send(content: data, completion: .contentProcessed { [self] error in
            pending -= 1
            if error != nil || thenClose { close() }
        })
    }
}

/// Every command a phone may send, mapped to the engine in one exhaustive switch. A command added to `LinkCommand` fails to compile until it is mapped here, and nothing here
/// reaches tools, skills, undo, login or quit. The phone's id becomes the surface of everything it starts or answers, so the audit says which phone allowed what.
enum LinkBridge {
    static func surface(_ device: PairedDevice) -> String { "phone:" + device.id.uuidString.prefix(8).lowercased() }

    static func perform(_ command: LinkCommand, from device: PairedDevice, backend: any EngineBackend, store: LinkStore, mentions: @Sendable (String) async -> [LinkMention] = { _ in [] }) async throws -> LinkReply {
        let surface = surface(device)
        switch command {
        case .run(let goal, let key):
            let start: @Sendable () async throws -> TaskRecord = { try task(await backend.perform(.run(goal: goal, options: RunOptions(surface: surface)))) }
            guard let key else { return .task(try await start()) }
            let record = try await store.runs.run(key: device.id.uuidString + ":" + String(key.prefix(64)), goal: goal, origin: surface, lookup: { id in
                guard case .task(let record)? = try? await backend.perform(.task(id: id)) else { return nil }
                return record
            }, start: start)
            return .task(record)
        case .resume(let id): return .task(try task(await backend.perform(.resume(task: id, surface: surface))))
        case .stop(let id): _ = try await backend.perform(.stop(task: id)); return .none
        case .steer(let id, let text): _ = try await backend.perform(.steer(task: id, text: text)); return .none
        case .approve(let id, let decision):
            // A phone answers for one action. Remembering "always" is a decision for the Mac.
            guard case .answered(let accepted) = try await backend.perform(.approve(id: id, decision: decision == .alwaysAllow ? .allowOnce : decision, surface: surface)) else { throw unexpected }
            return .answered(accepted: accepted)
        case .approvals:
            guard case .approvals(let list) = try await backend.perform(.approvals) else { throw unexpected }
            return .approvals(list.map { ApprovalCard(id: $0.id, taskID: $0.taskID, tool: $0.tool, action: $0.action, summary: $0.summary, risk: $0.risk, expiresAt: $0.expiresAt) })
        case .tasks(let limit):
            guard case .tasks(let list) = try await backend.perform(.tasks(limit: limit)) else { throw unexpected }
            return .tasks(list)
        case .task(let id): return .task(try task(await backend.perform(.task(id: id))))
        case .setStayAwake(let on):
            guard case .awake(let since) = try await backend.perform(.stayAwake(on ? .on(seconds: LinkServer.phoneStayAwake) : .off)) else { throw unexpected }
            return .stayAwake(since: since)
        case .stayAwakeStatus:
            guard case .awake(let since) = try await backend.perform(.stayAwake(.status)) else { throw unexpected }
            return .stayAwake(since: since)
        case .screen: throw EngineError(.internalError, "Screen requests are answered by the link, not the engine.")
        case .mentions(let query): return .mentions(Array(await mentions(String(query.prefix(100))).prefix(LinkMention.limit)))
        case .registerPush(var push):
            for token in [\PushRegistration.alertToken, \.liveActivityToken, \.startToken] where push[keyPath: token].map(APNs.isToken) == false { push[keyPath: token] = nil }
            store.update { _ = $0.report(device.id, push, at: .now) }
            return .none
        case .subscribe: throw EngineError(.internalError, "Subscriptions stream; they are not performed.")
        }
    }

    private static let unexpected = EngineError(.internalError, "The engine sent an unexpected reply.")

    private static func task(_ payload: Payload) throws -> TaskRecord {
        guard case .task(let record) = payload else { throw unexpected }
        return record
    }
}
