import CryptoKit
import Foundation

public enum LinkError: Error, Equatable, Sendable {
    case malformed, unsupportedVersion, untrusted, authentication, replay, oversized, exhausted
}

/// A long-term X25519 key: the Mac's identity, or one phone's.
public struct Identity: Sendable {
    private let raw: Data

    public init() { raw = Curve25519.KeyAgreement.PrivateKey().rawRepresentation }

    public init(rawRepresentation: Data) throws {
        _ = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawRepresentation)
        raw = rawRepresentation
    }

    public var rawRepresentation: Data { raw }
    public var publicKey: Data { key.publicKey.rawRepresentation }
    fileprivate var key: Curve25519.KeyAgreement.PrivateKey { try! .init(rawRepresentation: raw) }

    /// Eight bytes of the key's SHA-256 as `ab12-cd34-ef56-7890`, for a person to compare on two screens.
    public static func fingerprint(of publicKey: Data) -> String {
        let hex = SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", $0) }
        return stride(from: 0, to: hex.count, by: 2).map { hex[$0] + hex[$0 + 1] }.joined(separator: "-")
    }
}

public enum HandshakeMode: String, Codable, Sendable {
    /// Both sides already hold each other's static key.
    case paired
    /// A first meeting: the phone proves it scanned the Mac's one-time secret.
    case pairing
}

public struct ClientHello: Codable, Equatable, Sendable {
    public var version: Int
    public var mode: HandshakeMode
    public var deviceID: UUID
    public var devicePublicKey: Data
    public var name: String
    public var ephemeral: Data
    public var nonce: Data
}

public struct ServerHello: Codable, Equatable, Sendable {
    public var version: Int
    public var ephemeral: Data
    public var nonce: Data
}

public enum HandshakeReply: Codable, Equatable, Sendable {
    case accept(ServerHello)
    case reject(Reason)

    public enum Reason: String, Codable, Sendable { case unsupportedVersion, unknownDevice, pairingClosed }
}

/// Mutual authentication from static keys, forward secrecy from fresh ephemerals:
///  - paired:  secret = ee | es | se | ss  (es needs the Mac's key, se and ss need the phone's)
///  - pairing: secret = ee | es | psk      (es needs the Mac's key from the QR, psk is the one-time secret)
/// Nothing is trusted until the first sealed message opens: only a holder of every secret derives the keys.
enum KeySchedule {
    static let saltLabel = Data("rick-link/v1/salt\0".utf8)
    static let infoLabel = Data("rick-link/v1/session\0".utf8)

    static func transcript(_ c: ClientHello, mac: Data, server s: ServerHello) -> Data {
        var t = Data("rick-link/v1/transcript\0".utf8)
        func field(_ d: Data) { t.append(contentsOf: withUnsafeBytes(of: UInt16(d.count).bigEndian, Array.init)); t.append(d) }
        field(Data([UInt8(c.version), c.mode == .paired ? 0 : 1]))
        field(withUnsafeBytes(of: c.deviceID.uuid) { Data($0) })
        field(mac)
        field(c.devicePublicKey)
        field(Data(c.name.utf8))
        field(c.ephemeral)
        field(c.nonce)
        field(s.ephemeral)
        field(s.nonce)
        return t
    }

    /// 96 bytes: client-to-server key, server-to-client key, session id.
    static func derive(secret: Data, transcript: Data, clientNonce: Data, serverNonce: Data) -> (c2s: SymmetricKey, s2c: SymmetricKey, session: Data) {
        let salt = Data(SHA256.hash(data: saltLabel + clientNonce + serverNonce))
        let info = infoLabel + Data(SHA256.hash(data: transcript))
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info, outputByteCount: 96)
        let bytes = okm.withUnsafeBytes { Data($0) }
        return (SymmetricKey(data: bytes[0..<32]), SymmetricKey(data: bytes[32..<64]), Data(bytes[64..<96]))
    }

    static func shared(_ key: Curve25519.KeyAgreement.PrivateKey, _ peer: Data) throws -> Data {
        let secret = try key.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer))
        return secret.withUnsafeBytes { Data($0) }
    }
}

public struct ClientHandshake: Sendable {
    public let hello: ClientHello
    private let ephemeral: Data
    private let device: Identity
    private let macPublicKey: Data
    private let pairingSecret: Data?

    /// `pairingSecret` set means a first meeting; nil means this phone is already paired with the Mac whose key is `macPublicKey`.
    public init(device: Identity, deviceID: UUID, name: String, macPublicKey: Data, pairingSecret: Data? = nil) {
        let ephemeralKey = Curve25519.KeyAgreement.PrivateKey()
        self.device = device
        self.macPublicKey = macPublicKey
        self.pairingSecret = pairingSecret
        ephemeral = ephemeralKey.rawRepresentation
        hello = ClientHello(version: protocolVersion, mode: pairingSecret == nil ? .paired : .pairing, deviceID: deviceID, devicePublicKey: device.publicKey,
                            name: name, ephemeral: ephemeralKey.publicKey.rawRepresentation, nonce: Data.random(32))
    }

    public func finish(_ reply: ServerHello) throws -> SecureChannel {
        guard reply.version == protocolVersion else { throw LinkError.unsupportedVersion }
        guard reply.ephemeral.count == 32, reply.nonce.count == 32 else { throw LinkError.malformed }
        let e = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: ephemeral)
        var secret = try KeySchedule.shared(e, reply.ephemeral) + KeySchedule.shared(e, macPublicKey)
        if let pairingSecret { secret += pairingSecret } else {
            secret += try KeySchedule.shared(device.key, reply.ephemeral) + KeySchedule.shared(device.key, macPublicKey)
        }
        let keys = KeySchedule.derive(secret: secret, transcript: KeySchedule.transcript(hello, mac: macPublicKey, server: reply), clientNonce: hello.nonce, serverNonce: reply.nonce)
        return SecureChannel(send: keys.c2s, receive: keys.s2c, session: keys.session)
    }
}

public enum ServerHandshake {
    public enum Trust: Sendable {
        case paired(devicePublicKey: Data)
        case pairing(secret: Data)
    }

    /// The reply to send and the channel to seal with. Throws `.untrusted` when the hello claims a key other than the paired one, or a mode the trust does not allow.
    public static func accept(_ hello: ClientHello, mac: Identity, trust: Trust) throws -> (reply: ServerHello, channel: SecureChannel) {
        guard hello.version == protocolVersion else { throw LinkError.unsupportedVersion }
        guard hello.ephemeral.count == 32, hello.nonce.count == 32, hello.devicePublicKey.count == 32, hello.name.utf8.count <= 128 else { throw LinkError.malformed }
        let e = Curve25519.KeyAgreement.PrivateKey()
        let reply = ServerHello(version: protocolVersion, ephemeral: e.publicKey.rawRepresentation, nonce: Data.random(32))
        var secret = try KeySchedule.shared(e, hello.ephemeral) + KeySchedule.shared(mac.key, hello.ephemeral)
        switch trust {
        case .paired(let known):
            guard hello.mode == .paired, hello.devicePublicKey == known else { throw LinkError.untrusted }
            secret += try KeySchedule.shared(e, known) + KeySchedule.shared(mac.key, known)
        case .pairing(let psk):
            guard hello.mode == .pairing else { throw LinkError.untrusted }
            secret += psk
        }
        let keys = KeySchedule.derive(secret: secret, transcript: KeySchedule.transcript(hello, mac: mac.publicKey, server: reply), clientNonce: hello.nonce, serverNonce: reply.nonce)
        return (reply, SecureChannel(send: keys.s2c, receive: keys.c2s, session: keys.session))
    }
}

/// One direction pair of ChaCha20-Poly1305 streams. A sealed frame is `nonce(12) | ciphertext | tag(16)`, the nonce being 4 zero bytes and a counter
/// that grows by one per frame. TCP delivers in order, so the receiver accepts exactly the next counter: a replayed, dropped or reordered frame is refused.
public struct SecureChannel: Sendable {
    public static let overhead = 12 + 16
    public let sessionID: Data
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    init(send: SymmetricKey, receive: SymmetricKey, session: Data) {
        sendKey = send
        receiveKey = receive
        sessionID = session
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard sendCounter < .max else { throw LinkError.exhausted }
        let nonce = Self.nonce(sendCounter)
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: ChaChaPoly.Nonce(data: nonce), authenticating: sessionID)
        sendCounter += 1
        return box.combined
    }

    public mutating func open(_ sealed: Data) throws -> Data {
        guard sealed.count >= Self.overhead else { throw LinkError.malformed }
        guard sealed.prefix(12) == Self.nonce(receiveCounter) else { throw LinkError.replay }
        do {
            let plaintext = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: receiveKey, authenticating: sessionID)
            receiveCounter += 1
            return plaintext
        } catch { throw LinkError.authentication }
    }

    private static func nonce(_ counter: UInt64) -> Data { Data(repeating: 0, count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) } }
}

extension Data {
    static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }) }
}
