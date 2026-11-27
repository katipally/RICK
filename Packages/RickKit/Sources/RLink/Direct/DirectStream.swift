import CryptoKit
import Foundation
import Network
import os
@preconcurrency import Security

/// The reliable stream over a punched path: QUIC, which keeps the UDP port the punch opened and needs no second connection. Each side opens it from the port the probes used, so the
/// NAT mapping carries over, and the phone is the client. QUIC's TLS only gives the stream its shape: the Mac's certificate is shared by every Rick and nobody checks it,
/// and the handshake must name the punch's nonce (as the ALPN), which keeps strangers who find the open port out. Who is on the other end is settled by the link
/// handshake (`ClientHandshake`, `ServerHandshake`) that runs inside the stream, exactly as it does over TCP.
enum Direct {
    /// Gives the Mac's QUIC listener time to bind after its probes stop, before the phone's first handshake packet reaches a closed port.
    static let settle: TimeInterval = 0.3
    /// Total time the phone spends getting a stream, over several tries: a try that finds the port closed is refused at once and never recovers, so it is made again.
    static let connectWindow: TimeInterval = 6
    static let attempt: TimeInterval = 2
    /// How long the Mac's listener gets to bind before it is given up on.
    static let bindWindow: TimeInterval = 5
    /// How long the Mac's listener waits for the phone's first stream.
    static let acceptWindow: TimeInterval = 15
    /// Above the 45 s of silence the Mac already tolerates, so the link layer's own ping decides first.
    static let idleTimeout = 60_000

    static func alpn(_ nonce: Data) -> String {
        "rick/" + SHA256.hash(data: Data("rick-link/alpn".utf8) + nonce).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func parameters(nonce: Data, identity: sec_identity_t?) -> NWParameters {
        let quic = NWProtocolQUIC.Options(alpn: [alpn(nonce)])
        quic.idleTimeout = idleTimeout
        let security = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        if let identity {
            sec_protocol_options_set_local_identity(security, identity)
        } else {
            sec_protocol_options_set_verify_block(security, { _, _, done in done(true) }, DispatchQueue(label: "com.katipally.rick.link.verify"))
        }
        let parameters = NWParameters(quic: quic)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    // MARK: Phone

    /// A ready stream to the Mac over `path`. Waits `settle`, then tries up to `connectWindow` in all; throws `DirectError.timeout` when none got through.
    static func connect(_ path: Punched, nonce: Data, window: TimeInterval = connectWindow) async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: path.remote.port), let local = NWEndpoint.Port(rawValue: path.port) else { throw DirectError.closed }
        try await Task.sleep(for: .seconds(settle))
        let deadline = ContinuousClock.now + .seconds(window)
        while ContinuousClock.now < deadline {
            let parameters = parameters(nonce: nonce, identity: nil)
            parameters.requiredLocalEndpoint = .hostPort(host: path.remote.isIPv6 ? .ipv6(.any) : .ipv4(.any), port: local)
            let connection = NWConnection(host: NWEndpoint.Host(path.remote.host), port: port, using: parameters)
            if await ready(connection, within: attempt) { return connection }
            connection.cancel()
            try await Task.sleep(for: .seconds(0.3))
        }
        throw DirectError.timeout
    }

    private static func ready(_ connection: NWConnection, within seconds: TimeInterval) async -> Bool {
        let outcome: Bool? = try? await withTaskCancellationHandler {
            try await firstResult { finish in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(true))
                    case .waiting, .failed, .cancelled: finish(.success(false))
                    default: break
                    }
                }
                connection.start(queue: DispatchQueue(label: "com.katipally.rick.link.direct"))
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(.success(false)) }
            }
        } onCancel: { connection.cancel() }
        connection.stateUpdateHandler = nil
        return outcome ?? false
    }

    // MARK: Mac

    /// Starts listening for the phone on `path.port`, once the punch has closed its sockets. Throws when the port cannot be bound, the certificate cannot be loaded, the network is not up (`.waiting`)
    /// or the listener is not ready within `bindWindow`, and cancels the listener on every way out, including when the calling task is cancelled.
    static func listen(_ path: Punched, nonce: Data) async throws -> DirectListener {
        guard let identity = Self.identity else { throw DirectError.identity }
        guard let port = NWEndpoint.Port(rawValue: path.port) else { throw DirectError.closed }
        try Task.checkCancellation()
        let listener = try NWListener(using: parameters(nonce: nonce, identity: identity), on: port)
        let direct = DirectListener(listener)
        do {
            try await withTaskCancellationHandler {
                try await firstResult { (finish: @escaping @Sendable (Result<Void, Error>) -> Void) in
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready: finish(.success(()))
                        case .waiting(let error), .failed(let error): finish(.failure(error))
                        case .cancelled: finish(.failure(DirectError.closed))
                        default: break
                        }
                    }
                    listener.start(queue: DispatchQueue(label: "com.katipally.rick.link.listener"))
                    DispatchQueue.global().asyncAfter(deadline: .now() + bindWindow) { finish(.failure(DirectError.timeout)) }
                }
            } onCancel: { direct.cancel() }
        } catch {
            direct.cancel()
            throw error
        }
        listener.stateUpdateHandler = nil
        return direct
    }

    /// One certificate for every Mac. It is read from memory and never reaches the keychain.
    private static let identity: sec_identity_t? = {
        let options = [kSecImportExportPassphrase as String: "rick", kSecImportToMemoryOnly as String: true] as CFDictionary
        var items: CFArray?
        guard let data = Data(base64Encoded: certificate), SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
              let first = (items as? [[String: Any]])?.first, let identity = first[kSecImportItemIdentity as String] else { return nil }
        return sec_identity_create(identity as! SecIdentity)
    }()

    private static let certificate = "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"
}

/// The Mac's side of the stream. Hands over the phone's first stream and keeps the QUIC connection under it alive until `cancel`, which the caller makes when the link closes.
final class DirectListener: @unchecked Sendable {
    private let listener: NWListener
    private let streams: AsyncStream<NWConnection>
    private let ended: AsyncStream<NWConnection>.Continuation
    private let groups = OSAllocatedUnfairLock<[NWConnectionGroup]>(initialState: [])
    private let offered = OSAllocatedUnfairLock(initialState: false)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let ending = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    init(_ listener: NWListener) {
        self.listener = listener
        let (streams, continuation) = AsyncStream<NWConnection>.makeStream()
        (self.streams, ended) = (streams, continuation)
        listener.newConnectionGroupHandler = { [groups, offered] group in
            groups.withLock { $0.append(group) }
            group.newConnectionHandler = { stream in
                if offered.withLock({ defer { $0 = true }; return $0 }) { stream.cancel() } else { continuation.yield(stream) }
            }
            group.start(queue: DispatchQueue(label: "com.katipally.rick.link.group"))
        }
    }

    /// The phone's first stream, not started: the owner starts it like any accepted connection. Throws `DirectError.timeout` when none arrives in `window` or the listener was cancelled, and cancels the listener.
    func accept(window: TimeInterval = Direct.acceptWindow) async throws -> NWConnection {
        let timer = Task { try await Task.sleep(for: .seconds(window)); cancel() }
        defer { timer.cancel() }
        var iterator = streams.makeAsyncIterator()
        guard let stream = await iterator.next() else { throw DirectError.timeout }
        return stream
    }

    /// Runs `action` once when the listener ends, or at once if it already has. The owner of a router port mapping uses it to give the mapping back.
    func onCancel(_ action: @escaping @Sendable () -> Void) {
        ending.withLock { $0 = action }
        if cancelled.withLock({ $0 }) { ending.withLock { $0.take() }?() }
    }

    /// Safe to call from every owner: the timer, the link and the punch each end it, and Network logs a second cancel.
    func cancel() {
        guard !cancelled.withLock({ defer { $0 = true }; return $0 }) else { return }
        listener.cancel()
        ended.finish()
        groups.withLock { $0.forEach { $0.cancel() }; $0.removeAll() }
        ending.withLock { $0.take() }?()
    }
}
