import CryptoKit
import Foundation
import Network
import os
@preconcurrency import Security

/// The reliable stream over a punched path: QUIC, which keeps the UDP port the punch opened and needs no second connection. Each side opens it from the port the probes used, so the
/// NAT mapping carries over, and the phone is the client. Each side presents a certificate made for this meeting and demands the one the other side named through iCloud
/// (`DirectTrust`), so a peer that does not hold that key is refused in the TLS handshake, which must also name the punch's nonce (as the ALPN). Who is on the other end is settled
/// by the companion handshake (`ClientHandshake`, `ServerHandshake`) that runs inside the stream, exactly as it does over TCP.
public enum Direct {
    /// Gives the Mac's QUIC listener time to bind after its probes stop, before the phone's first handshake packet reaches a closed port.
    static let settle: TimeInterval = 0.3
    /// Total time the phone spends getting a stream, over several tries: a try that finds the port closed is refused at once and never recovers, so it is made again.
    public static let connectWindow: TimeInterval = 6
    static let attempt: TimeInterval = 2
    /// How long the Mac's listener gets to bind before it is given up on.
    static let bindWindow: TimeInterval = 5
    /// How long the Mac's listener waits for the phone's first stream.
    public static let acceptWindow: TimeInterval = 15
    /// Above the 45 s of silence the Mac already tolerates, so the companion layer's own ping decides first.
    static let idleTimeout = 60_000

    static func alpn(_ nonce: Data) -> String {
        "rick/" + SHA256.hash(data: Data("rick-direct/alpn".utf8) + nonce).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func parameters(nonce: Data, trust: DirectTrust) -> NWParameters {
        let quic = NWProtocolQUIC.Options(alpn: [alpn(nonce)])
        quic.idleTimeout = idleTimeout
        let security = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_local_identity(security, trust.identity.identity)
        sec_protocol_options_set_peer_authentication_required(security, true)
        let peer = trust.peer
        sec_protocol_options_set_verify_block(security, { metadata, _, done in done(DirectIdentity.matches(metadata, peer)) }, DispatchQueue(label: "com.rick.direct.verify"))
        let parameters = NWParameters(quic: quic)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    // MARK: Phone

    /// A ready stream to the Mac over `path`. Waits `settle`, then tries up to `connectWindow` in all; throws `DirectError.timeout` when none got through.
    public static func connect(_ path: Punched, nonce: Data, trust: DirectTrust, window: TimeInterval = connectWindow) async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: path.remote.port), let local = NWEndpoint.Port(rawValue: path.port) else { throw DirectError.closed }
        try await Task.sleep(for: .seconds(settle))
        let deadline = ContinuousClock.now + .seconds(window)
        while ContinuousClock.now < deadline {
            let parameters = parameters(nonce: nonce, trust: trust)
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
                connection.start(queue: DispatchQueue(label: "com.rick.direct"))
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(.success(false)) }
            }
        } onCancel: { connection.cancel() }
        connection.stateUpdateHandler = nil
        return outcome ?? false
    }

    // MARK: Mac

    /// Starts listening for the phone on `path.port`, once the punch has closed its sockets. Throws when the port cannot be bound, the network is not up (`.waiting`)
    /// or the listener is not ready within `bindWindow`, and cancels the listener on every way out, including when the calling task is cancelled.
    public static func listen(_ path: Punched, nonce: Data, trust: DirectTrust) async throws -> DirectListener {
        guard let port = NWEndpoint.Port(rawValue: path.port) else { throw DirectError.closed }
        try Task.checkCancellation()
        let listener = try NWListener(using: parameters(nonce: nonce, trust: trust), on: port)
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
                    listener.start(queue: DispatchQueue(label: "com.rick.direct.listener"))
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
public final class DirectListener: @unchecked Sendable {
    private let listener: NWListener
    private let streams: AsyncStream<NWConnection>
    private let ended: AsyncStream<NWConnection>.Continuation
    private let groups = OSAllocatedUnfairLock<[NWConnectionGroup]>(initialState: [])
    private let offered = OSAllocatedUnfairLock(initialState: false)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(_ listener: NWListener) {
        self.listener = listener
        let (streams, continuation) = AsyncStream<NWConnection>.makeStream()
        (self.streams, ended) = (streams, continuation)
        listener.newConnectionGroupHandler = { [groups, offered] group in
            groups.withLock { $0.append(group) }
            group.newConnectionHandler = { stream in
                if offered.withLock({ defer { $0 = true }; return $0 }) { stream.cancel() } else { continuation.yield(stream) }
            }
            group.start(queue: DispatchQueue(label: "com.rick.direct.group"))
        }
    }

    /// The phone's first stream, not started: the owner starts it like any accepted connection. Throws `DirectError.timeout` when none arrives in `window` or the listener was cancelled, and cancels the listener.
    public func accept(window: TimeInterval = Direct.acceptWindow) async throws -> NWConnection {
        let timer = Task { try await Task.sleep(for: .seconds(window)); cancel() }
        defer { timer.cancel() }
        var iterator = streams.makeAsyncIterator()
        guard let stream = await iterator.next() else { throw DirectError.timeout }
        return stream
    }

    /// Safe to call from every owner: the timer, the link and the punch each end it, and Network logs a second cancel.
    public func cancel() {
        guard !cancelled.withLock({ defer { $0 = true }; return $0 }) else { return }
        listener.cancel()
        ended.finish()
        groups.withLock { $0.forEach { $0.cancel() }; $0.removeAll() }
    }
}
