import CryptoKit
import Foundation
import RHome

/// Who may use the link is whoever holds the account's link secret, which iCloud Keychain carries to the devices of one Apple ID. The Mac makes it; the phone reads it. No pairing step.
/// The secret and each Mac's public key are synchronizable items in the shared access group. A Mac's private key is a local item and never syncs.
enum LinkTrust {
    static let service = "com.katipally.rick.link"
    private static let secretAccount = "secret"
    private static func publicAccount(_ mac: String) -> String { "mac-public." + mac }
    private static func privateAccount(_ mac: String) -> String { "mac-key." + mac }

    /// `syncs` is false when this build has no entitlement for iCloud Keychain, so the items above exist on this Mac only and no phone can ever read them.
    struct Mac: Sendable { let secret: Data; let identity: LinkIdentity; let syncs: Bool }
    struct Phone: Sendable { let secret: Data; let macPublicKey: Data }

    private static func bytes(_ text: String?, count: Int) -> Data? { text.flatMap { Data(base64Encoded: $0) }.flatMap { $0.count == count ? $0 : nil } }

    /// Reads, or on first use creates, the account's secret and this Mac's key, and publishes the key's public half beside the secret. Blocking `SecItem` calls, at most eight: run it off the main actor.
    /// A second Mac finds the secret in place and keeps it. Two Macs creating it in the same instant could each keep their own until iCloud settles; the loser's phones fail the handshake and retry.
    /// `rotating` replaces the secret and this Mac's key with new ones, which phones pick up as iCloud Keychain delivers them.
    static func provision(mac: String, rotating: Bool = false) throws -> Mac {
        let shared = Keychain.shared(service: service), local = Keychain(service: service)
        let secret: Data
        if !rotating, let kept = bytes(try shared.read(secretAccount), count: 32) { secret = kept } else {
            secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try shared.save(secret.base64EncodedString(), for: secretAccount)
        }
        let identity: LinkIdentity
        if !rotating, let kept = bytes(try local.read(privateAccount(mac)), count: 32), let found = try? LinkIdentity(rawRepresentation: kept) { identity = found } else {
            identity = LinkIdentity()
            try local.save(identity.rawRepresentation.base64EncodedString(), for: privateAccount(mac))
        }
        let published = identity.publicKey.base64EncodedString()
        if try shared.read(publicAccount(mac)) != published { try shared.save(published, for: publicAccount(mac)) }
        // A shared Keychain that fell back to the local one holds the secret locally, which is the one case this copy is refused for want of the entitlement.
        let syncs = (try? shared.copyToSynchronized(secretAccount, from: local)) != .unavailable
        return Mac(secret: secret, identity: identity, syncs: syncs)
    }

    /// Nil until iCloud Keychain has delivered both items, which on a new phone can take a while; the caller retries.
    static func phone(mac: String) throws -> Phone? {
        let shared = Keychain.shared(service: service)
        guard let secret = bytes(try shared.read(secretAccount), count: 32), let key = bytes(try shared.read(publicAccount(mac)), count: 32) else { return nil }
        return Phone(secret: secret, macPublicKey: key)
    }
}
