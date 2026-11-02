import Foundation
import RLink
import Security

/// Where the link keeps what must not sit in a file: the Mac's key and the owner's APNs key.
public protocol LinkSecrets: Sendable {
    func read(_ account: String) -> Data?
    @discardableResult func write(_ data: Data, account: String) -> Bool
}

/// The login keychain, readable only while the Mac is unlocked and never synced.
public struct KeychainSecrets: LinkSecrets {
    public let service: String
    public init(service: String = "com.rick.link") { self.service = service }

    public func read(_ account: String) -> Data? {
        var out: CFTypeRef?
        let query = key(account) + [kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    public func write(_ data: Data, account: String) -> Bool {
        let fresh = key(account) + [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        SecItemDelete(key(account) as CFDictionary)
        return SecItemAdd(fresh as CFDictionary, nil) == errSecSuccess
    }

    private func key(_ account: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] }
}

private func + (a: [CFString: Any], b: [CFString: Any]) -> [CFString: Any] { a.merging(b) { $1 } }

/// For tests and fakes: nothing leaves the process.
public final class MemorySecrets: LinkSecrets, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    public func read(_ account: String) -> Data? { lock.withLock { items[account] } }
    public func write(_ data: Data, account: String) -> Bool { lock.withLock { items[account] = data }; return true }
}

/// The owner's APNs key as `rick pair apns` stored it.
struct APNsSettings: Codable, Equatable {
    var pem: String, keyID: String, teamID: String, bundleID: String
}

extension LinkSecrets {
    /// The Mac's long-term key, made on first use. Nil when the keychain refuses it: the link then stays off rather than run on a key it cannot keep.
    func macIdentity() -> Identity? {
        if let raw = read("mac-identity"), let identity = try? Identity(rawRepresentation: raw) { return identity }
        let fresh = Identity()
        return write(fresh.rawRepresentation, account: "mac-identity") ? fresh : nil
    }

    var apns: APNsSettings? { read("apns").flatMap { try? JSONDecoder().decode(APNsSettings.self, from: $0) } }
}
