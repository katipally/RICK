import Foundation
import Network
import os

/// One connection: TCP, or a QUIC stream from the direct path. `NWConnection` calls back on `queue`; this turns that into async calls.
/// `connection` is the handle a later lane needs (a QUIC datagram flow rides the same connection).
final class Link: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "com.katipally.rick.link")
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(to endpoint: NWEndpoint, timeout: Int = 6) {
        connection = NWConnection(to: endpoint, using: Link.tcp(timeout: timeout))
    }

    /// Wraps a connection that was accepted or is already ready; `open` starts it if it is not.
    init(_ connection: NWConnection) { self.connection = connection }

    static func tcp(timeout: Int? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        if let timeout { tcp.connectionTimeout = timeout }
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// Resolves when the connection is ready. A connection that must wait for a route fails at once, so the next address gets its turn.
    func open() async throws {
        if case .ready = connection.state { return watch() }
        let box = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
        let finish: @Sendable (Result<Void, Error>) -> Void = { result in box.withLock { $0.take() }?.resume(with: result) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.withLock { $0 = continuation }
                if Task.isCancelled { return finish(.failure(LinkError.closed)) }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error), .waiting(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(LinkError.closed))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: { close() }
        watch()
    }

    /// A network switch leaves a ready connection waiting or not viable instead of failing it, and the pending receive would sit until the keepalive gave up.
    private func watch() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting, .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in if !viable { self?.close() } }
    }

    /// Cancelling the task closes the link, which is what ends the read.
    func receive() async throws -> Data {
        let box = OSAllocatedUnfairLock<CheckedContinuation<Data, Error>?>(initialState: nil)
        let finish: @Sendable (Result<Data, Error>) -> Void = { result in box.withLock { $0.take() }?.resume(with: result) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.withLock { $0 = continuation }
                if Task.isCancelled { return finish(.failure(CancellationError())) }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, _, error in
                    if let error { finish(.failure(error)) }
                    else if let data, !data.isEmpty { finish(.success(data)) }
                    else { finish(.failure(LinkError.closed)) }
                }
            }
        } onCancel: {
            close()
            finish(.failure(CancellationError()))
        }
    }

    /// Queues the bytes in call order. A failed send closes the link, which ends the pending receive. `completion` runs once the network stack has taken the bytes, or failed to.
    func enqueue(_ data: Data, completion: (@Sendable () -> Void)? = nil) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
            completion?()
        })
    }

    /// Every owner closes: the watchdog, the read, the run and a failed send. Network logs a second cancel.
    func close() {
        guard !closed.withLock({ defer { $0 = true }; return $0 }) else { return }
        connection.cancel()
    }
}

/// An open link that has finished the handshake: seals what goes out and opens what comes in. An actor so the channel's counters follow wire order.
actor Session {
    let link: Link
    private var channel: SecureChannel
    private var decoder: FrameDecoder
    private(set) var lastReceived = Date()

    /// `decoder` is the handshake's, so bytes it already took stay in order.
    init(link: Link, channel: SecureChannel, decoder: FrameDecoder) {
        self.link = link
        self.channel = channel
        self.decoder = decoder
    }

    func send(_ message: LinkMessage, completion: (@Sendable () -> Void)? = nil) throws {
        link.enqueue(Frame.encode(try channel.seal(message.wire())), completion: completion)
    }

    func next() async throws -> [LinkMessage] {
        let data = try await link.receive()
        lastReceived = Date()
        return try decoder.push(data).map { try LinkMessage(wire: try channel.open($0)) }
    }

    /// The peer proved it holds the keys, so frames may be as large as `Frame.limit`.
    func admit() { decoder.maxLength = Frame.limit }

    nonisolated func close() { link.close() }
}
