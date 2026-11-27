import CryptoKit
import Foundation

public enum LinkError: Error, Equatable, Sendable {
    case malformed, unsupportedVersion, untrusted, authentication, replay, oversized, exhausted
    case closed, notTrusted, wrongMac, timeout, iCloud(String)
}

/// The version both peers must speak. A change a peer of another version could misread bumps it; new kinds of `LinkControl` need no bump, because a receiver ignores a kind it does not know.
let linkVersion = 1

/// The Mac's long-term X25519 key. Its private half never leaves the Mac; the phone reads the public half from iCloud Keychain.
struct LinkIdentity: Sendable {
    fileprivate let key: Curve25519.KeyAgreement.PrivateKey

    init() { key = Curve25519.KeyAgreement.PrivateKey() }

    /// Throws on bytes that are not a key, such as a corrupted Keychain item.
    init(rawRepresentation: Data) throws { key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawRepresentation) }

    var rawRepresentation: Data { key.rawRepresentation }
    var publicKey: Data { key.publicKey.rawRepresentation }
}

struct ClientHello: Codable, Equatable, Sendable {
    var version: Int
    var deviceID: String
    var name: String
    var ephemeral: Data
    var nonce: Data

    /// The most UTF-8 bytes of a device name the Mac accepts in a hello.
    static let nameLimit = 128

    /// `name` cut to whole characters that fit `nameLimit`, so a long name never fails a handshake.
    static func clamped(_ name: String) -> String {
        var bytes = 0
        return String(name.prefix { bytes += $0.utf8.count; return bytes <= nameLimit })
    }
}

struct ServerHello: Codable, Equatable, Sendable {
    var version: Int
    var ephemeral: Data
    var nonce: Data
}

enum HandshakeReply: Codable, Equatable, Sendable {
    case accept(ServerHello)
    case reject(Reason)

    enum Reason: String, Codable, Sendable { case unsupportedVersion }
}

/// Mutual authentication from the Mac's static key and the account's link secret, forward secrecy from fresh ephemerals: secret = ee | es | psk.
/// `es` needs the Mac's private key, `psk` the link secret that only this iCloud account's devices hold. Nothing is trusted until the first sealed message opens:
/// only a holder of every part derives the keys.
enum KeySchedule {
    static let saltLabel = Data("rick-link/v1/salt\0".utf8)
    static let infoLabel = Data("rick-link/v1/session\0".utf8)

    static func transcript(_ c: ClientHello, mac: Data, server s: ServerHello) -> Data {
        var t = Data("rick-link/v1/transcript\0".utf8)
        func field(_ d: Data) { t.append(contentsOf: withUnsafeBytes(of: UInt16(d.count).bigEndian, Array.init)); t.append(d) }
        field(Data([UInt8(c.version)]))
        field(Data(c.deviceID.utf8))
        field(mac)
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

struct ClientHandshake: Sendable {
    let hello: ClientHello
    private let ephemeral: Data
    private let macPublicKey: Data
    private let linkSecret: Data

    init(linkSecret: Data, macPublicKey: Data, deviceID: String, name: String) {
        let ephemeralKey = Curve25519.KeyAgreement.PrivateKey()
        self.macPublicKey = macPublicKey
        self.linkSecret = linkSecret
        ephemeral = ephemeralKey.rawRepresentation
        hello = ClientHello(version: linkVersion, deviceID: deviceID, name: ClientHello.clamped(name), ephemeral: ephemeralKey.publicKey.rawRepresentation, nonce: Data.random(32))
    }

    func finish(_ reply: ServerHello) throws -> SecureChannel {
        guard reply.version == hello.version else { throw LinkError.unsupportedVersion }
        guard reply.ephemeral.count == 32, reply.nonce.count == 32 else { throw LinkError.malformed }
        let e = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: ephemeral)
        let secret = try KeySchedule.shared(e, reply.ephemeral) + KeySchedule.shared(e, macPublicKey) + linkSecret
        let keys = KeySchedule.derive(secret: secret, transcript: KeySchedule.transcript(hello, mac: macPublicKey, server: reply), clientNonce: hello.nonce, serverNonce: reply.nonce)
        return SecureChannel(send: keys.c2s, receive: keys.s2c, session: keys.session)
    }
}

enum ServerHandshake {
    /// The reply to send and the channel to seal with. Throws `.unsupportedVersion` or `.malformed` for a hello this Mac cannot answer.
    static func accept(_ hello: ClientHello, mac: LinkIdentity, linkSecret: Data) throws -> (reply: ServerHello, channel: SecureChannel) {
        guard hello.version == linkVersion else { throw LinkError.unsupportedVersion }
        guard hello.ephemeral.count == 32, hello.nonce.count == 32, hello.name.utf8.count <= ClientHello.nameLimit, hello.deviceID.utf8.count <= 64 else { throw LinkError.malformed }
        let e = Curve25519.KeyAgreement.PrivateKey()
        let reply = ServerHello(version: hello.version, ephemeral: e.publicKey.rawRepresentation, nonce: Data.random(32))
        let secret = try KeySchedule.shared(e, hello.ephemeral) + KeySchedule.shared(mac.key, hello.ephemeral) + linkSecret
        let keys = KeySchedule.derive(secret: secret, transcript: KeySchedule.transcript(hello, mac: mac.publicKey, server: reply), clientNonce: hello.nonce, serverNonce: reply.nonce)
        return (reply, SecureChannel(send: keys.s2c, receive: keys.c2s, session: keys.session))
    }
}

/// One direction pair of ChaCha20-Poly1305 streams. A sealed frame is `nonce(12) | ciphertext | tag(16)`, the nonce being 4 zero bytes and a counter
/// that grows by one per frame. A reliable stream delivers in order, so the receiver accepts exactly the next counter: a replayed, dropped or reordered frame is refused.
/// An unreliable lane cannot use this counter rule; it would seal under its own key derived from `sessionID`.
struct SecureChannel: Sendable {
    static let overhead = 12 + 16
    let sessionID: Data
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    init(send: SymmetricKey, receive: SymmetricKey, session: Data) {
        sendKey = send
        receiveKey = receive
        sessionID = session
    }

    mutating func seal(_ plaintext: Data) throws -> Data {
        guard sendCounter < .max else { throw LinkError.exhausted }
        let nonce = Self.nonce(sendCounter)
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: ChaChaPoly.Nonce(data: nonce), authenticating: sessionID)
        sendCounter += 1
        return box.combined
    }

    mutating func open(_ sealed: Data) throws -> Data {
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
