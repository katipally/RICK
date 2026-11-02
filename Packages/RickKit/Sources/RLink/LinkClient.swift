import Foundation
import Network
import os
import RCore

public enum LinkClientError: Error, LocalizedError, Equatable {
    case unreachable(String)
    /// The Mac does not know this phone, or is not offering a pairing code.
    case rejected(HandshakeReply.Reason)
    case disconnected
    /// The stream fell too far behind and stopped. Subscribe again with the last `seq` seen.
    case overrun
    case timedOut
    /// The Mac answered the request with an error.
    case remote(LinkErrorCode, String)

    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): why
        case .rejected(let reason): "The Mac refused this phone: \(reason.rawValue)."
        case .disconnected: "The Mac closed the connection."
        case .overrun: "The stream fell behind and was cut off."
        case .timedOut: "The Mac did not answer in time."
        case .remote(_, let message): message
        }
    }
}

public struct LinkStream: Sendable {
    public let truncated: Bool
    public let events: AsyncThrowingStream<EventEnvelope, Error>
    public init(truncated: Bool, events: AsyncThrowingStream<EventEnvelope, Error>) { self.truncated = truncated; self.events = events }
}

/// The phone's end of the link: one authenticated, encrypted connection to one Mac. Safe to use from several tasks.
/// Reconnecting is the caller's: build a fresh client and subscribe again with the last `seq` it saw.
public final class LinkClient: Sendable {
    private enum Phase { case reply, ack, ready }
    private struct State {
        var phase = Phase.reply, over = false, greeted = false, next = 1, lastHeard = Date()
        var decoder = FrameDecoder()
        var channel: SecureChannel?
        var handshake: ClientHandshake?
        var calls: [Int: CheckedContinuation<LinkReply, Error>] = [:]
        var streams: [Int: AsyncThrowingStream<EventEnvelope, Error>.Continuation] = [:]
        var greeting: CheckedContinuation<(UUID, String), Error>?
        var frames: AsyncStream<ScreenFrame>.Continuation?
        var ends: AsyncStream<ScreenState>.Continuation?
    }
    private let connection: NWConnection
    private let state: OSAllocatedUnfairLock<State>
    public let macID: UUID
    public let macName: String
    /// The newest screen frame, when the phone asked for them. Only the latest is kept, so a slow phone never queues stale ones.
    public let frames: AsyncStream<ScreenFrame>
    /// Why the Mac stopped the screen by itself, when it did.
    public let ends: AsyncStream<ScreenState>

    /// Connects, authenticates and greets. `pairingSecret` set means a first meeting with a code from `rick pair`; nil means this phone is already paired with `macPublicKey`.
    public static func connect(to endpoint: Endpoint, device: Identity, deviceID: UUID, name: String, macPublicKey: Data, pairingSecret: Data? = nil, timeout: Duration = .seconds(8)) async throws -> LinkClient {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw LinkClientError.unreachable("That port is not valid.") }
        return try await connect(over: NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: Self.parameters), device: device, deviceID: deviceID, name: name, macPublicKey: macPublicKey, pairingSecret: pairingSecret, timeout: timeout)
    }

    /// The same over a connection that is not started, or is ready already, such as the stream a direct meeting opens. It runs the same handshake, and `close` cancels the connection.
    public static func connect(over connection: NWConnection, device: Identity, deviceID: UUID, name: String, macPublicKey: Data, pairingSecret: Data? = nil, timeout: Duration = .seconds(8)) async throws -> LinkClient {
        let handshake = ClientHandshake(device: device, deviceID: deviceID, name: name, macPublicKey: macPublicKey, pairingSecret: pairingSecret)
        let state = OSAllocatedUnfairLock(initialState: State())
        state.withLock { $0.handshake = handshake }
        let queue = DispatchQueue(label: "com.rick.link.client")
        let (macID, macName): (UUID, String) = try await withCheckedThrowingContinuation { greeting in
            state.withLock { $0.greeting = greeting }
            let begin: @Sendable () -> Void = {
                guard state.withLock({ let first = !$0.greeted; $0.greeted = true; return first }) else { return }
                guard let hello = try? LinkJSON.encode(handshake.hello) else { return Self.fail(state, connection, LinkClientError.disconnected) }
                connection.send(content: Framing.encode(hello), completion: .contentProcessed { error in if error != nil { Self.fail(state, connection, LinkClientError.disconnected) } })
                Self.receive(connection, state)
            }
            connection.stateUpdateHandler = { change in
                switch change {
                case .ready: begin()
                case .failed(let error), .waiting(let error): Self.fail(state, connection, LinkClientError.unreachable(error.localizedDescription))
                case .cancelled: Self.fail(state, connection, LinkClientError.disconnected)
                default: break
                }
            }
            if connection.state == .ready { begin() } else { connection.start(queue: queue) }
            Task {
                try? await Task.sleep(for: timeout)
                if state.withLock({ $0.greeting != nil }) { Self.fail(state, connection, LinkClientError.timedOut) }
            }
        }
        let (frames, feed) = AsyncStream.makeStream(of: ScreenFrame.self, bufferingPolicy: .bufferingNewest(1))
        let (ends, endFeed) = AsyncStream.makeStream(of: ScreenState.self)
        state.withLock { $0.frames = feed; $0.ends = endFeed }
        let client = LinkClient(connection: connection, state: state, macID: macID, macName: macName, frames: frames, ends: ends)
        client.watchSilence()
        return client
    }

    private static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        return NWParameters(tls: nil, tcp: tcp)
    }

    private init(connection: NWConnection, state: OSAllocatedUnfairLock<State>, macID: UUID, macName: String, frames: AsyncStream<ScreenFrame>, ends: AsyncStream<ScreenState>) {
        self.connection = connection; self.state = state; self.macID = macID; self.macName = macName; self.frames = frames; self.ends = ends
    }

    public func close() { Self.fail(state, connection, LinkClientError.disconnected) }

    public func request(_ command: LinkCommand) async throws -> LinkReply {
        try await withCheckedThrowingContinuation { call in
            let id = state.withLock { s -> Int? in
                guard !s.over else { return nil }
                defer { s.next += 1 }
                s.calls[s.next] = call
                return s.next
            }
            guard let id else { return call.resume(throwing: LinkClientError.disconnected) }
            send(.request(id: id, command: command))
        }
    }

    /// Replays events with `seq > since`, then follows live. `task` nil follows every task.
    public func subscribe(task: TaskID?, since: UInt64) async throws -> LinkStream {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: EventEnvelope.self, bufferingPolicy: .unbounded)
        let id = state.withLock { s -> Int? in
            guard !s.over else { return nil }
            defer { s.next += 1 }
            s.streams[s.next] = continuation
            return s.next
        }
        guard let id else { throw LinkClientError.disconnected }
        let reply: LinkReply = try await withCheckedThrowingContinuation { call in
            state.withLock { $0.calls[id] = call }
            send(.request(id: id, command: .subscribe(task: task, since: since)))
        }
        guard case .subscribed(let truncated) = reply else { throw LinkClientError.disconnected }
        continuation.onTermination = { [weak self] _ in
            guard let self, state.withLock({ $0.streams.removeValue(forKey: id) != nil && !$0.over }) else { return }
            send(.cancel(id: id))
        }
        return LinkStream(truncated: truncated, events: stream)
    }

    private func send(_ message: ClientMessage) {
        let sent = state.withLock { s -> Bool in
            guard !s.over, let payload = try? LinkJSON.encode(message), let sealed = try? s.channel?.seal(payload) else { return false }
            connection.send(content: Framing.encode(sealed), completion: .contentProcessed { _ in })
            return true
        }
        if !sent { Self.fail(state, connection, LinkClientError.disconnected) }
    }

    /// The Mac pings every 15 seconds, so a link silent for 40 is dead even if TCP has not noticed.
    private func watchSilence() {
        Task { [state, connection] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                let (over, quiet) = state.withLock { ($0.over, Date().timeIntervalSince($0.lastHeard) > 40) }
                if over { return }
                if quiet { return Self.fail(state, connection, LinkClientError.timedOut) }
            }
        }
    }

    private static func receive(_ connection: NWConnection, _ state: OSAllocatedUnfairLock<State>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, finished, error in
            if let data {
                do { try consume(data, connection, state) } catch { return fail(state, connection, error) }
            }
            if finished || error != nil { fail(state, connection, LinkClientError.disconnected) } else { receive(connection, state) }
        }
    }

    private static func consume(_ data: Data, _ connection: NWConnection, _ state: OSAllocatedUnfairLock<State>) throws {
        enum Next { case sendHello(Data), greeted(UUID, String), message(ServerMessage) }
        let frames = try state.withLock { s in try s.decoder.push(data) }
        for frame in frames {
            let next: Next = try state.withLock { s in
                s.lastHeard = Date()
                switch s.phase {
                case .reply:
                    guard let handshake = s.handshake else { throw LinkError.malformed }
                    switch try LinkJSON.decode(HandshakeReply.self, from: frame) {
                    case .reject(let reason): throw LinkClientError.rejected(reason)
                    case .accept(let hello):
                        s.channel = try handshake.finish(hello)
                        s.handshake = nil
                        s.phase = .ack
                        guard let sealed = try s.channel?.seal(try LinkJSON.encode(ClientMessage.hello(protocolVersion: protocolVersion))) else { throw LinkError.malformed }
                        return .sendHello(Framing.encode(sealed))
                    }
                case .ack, .ready:
                    guard let plain = try s.channel?.open(frame) else { throw LinkError.malformed }
                    let message = try LinkJSON.decode(ServerMessage.self, from: plain)
                    if s.phase == .ack {
                        guard case .helloAck(let id, let name) = message else { throw LinkError.malformed }
                        s.phase = .ready
                        s.decoder.maxLength = Framing.limit
                        return .greeted(id, name)
                    }
                    return .message(message)
                }
            }
            switch next {
            case .sendHello(let bytes): connection.send(content: bytes, completion: .contentProcessed { _ in })
            case .greeted(let id, let name): state.withLock { $0.greeting.take()?.resume(returning: (id, name)) }
            case .message(let message): dispatch(message, connection, state)
            }
        }
    }

    private static func dispatch(_ message: ServerMessage, _ connection: NWConnection, _ state: OSAllocatedUnfairLock<State>) {
        switch message {
        case .ok(let id, let reply): state.withLock { $0.calls.removeValue(forKey: id)?.resume(returning: reply) }
        case .failure(let id, let code, let text): state.withLock { $0.calls.removeValue(forKey: id)?.resume(throwing: LinkClientError.remote(code, text)) }
        case .event(let id, let envelope): state.withLock { _ = $0.streams[id]?.yield(envelope) }
        case .end(let id, let reason): state.withLock { $0.streams.removeValue(forKey: id)?.finish(throwing: reason == .overrun ? LinkClientError.overrun : LinkClientError.disconnected) }
        case .ping(let n):
            state.withLock { s in
                guard let sealed = try? s.channel?.seal((try? LinkJSON.encode(ClientMessage.pong(n))) ?? Data()) else { return }
                connection.send(content: Framing.encode(sealed), completion: .contentProcessed { _ in })
            }
        case .frame(let frame): state.withLock { _ = $0.frames?.yield(frame) }
        case .screenEnded(let why): state.withLock { _ = $0.ends?.yield(why) }
        case .helloAck, .pong: break
        }
    }

    private static func fail(_ state: OSAllocatedUnfairLock<State>, _ connection: NWConnection, _ error: Error) {
        let (calls, streams, greeting) = state.withLock { s -> ([CheckedContinuation<LinkReply, Error>], [AsyncThrowingStream<EventEnvelope, Error>.Continuation], CheckedContinuation<(UUID, String), Error>?) in
            s.over = true
            s.frames?.finish(); s.frames = nil
            s.ends?.finish(); s.ends = nil
            defer { s.calls = [:]; s.streams = [:]; s.greeting = nil }
            return (Array(s.calls.values), Array(s.streams.values), s.greeting)
        }
        connection.cancel()
        calls.forEach { $0.resume(throwing: error) }
        streams.forEach { $0.finish(throwing: error) }
        greeting?.resume(throwing: error)
    }
}

private extension Optional {
    mutating func take() -> Wrapped? { defer { self = nil }; return self }
}
