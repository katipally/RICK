import Foundation
import RLink
import Security

protocol SecretStore: Sendable {
    func read(_ account: String) -> Data?
    @discardableResult func write(_ data: Data, account: String) -> Bool
    func remove(_ account: String)
}

/// The iOS keychain, readable after the first unlock so a push-woken launch can reconnect, and never synced off this phone.
struct KeychainStore: SecretStore {
    let service: String
    init(service: String = "com.rick.phone") { self.service = service }

    private func key(_ account: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] }

    func read(_ account: String) -> Data? {
        var out: CFTypeRef?
        let query = key(account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    func write(_ data: Data, account: String) -> Bool {
        remove(account)
        let fresh = key(account).merging([kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        return SecItemAdd(fresh as CFDictionary, nil) == errSecSuccess
    }

    func remove(_ account: String) { SecItemDelete(key(account) as CFDictionary) }
}

/// The one Mac this phone is paired with. The Mac's key came from the QR code and is what every later connection is checked against.
struct PairedMac: Codable, Equatable, Sendable {
    var macID: UUID
    var name: String
    var publicKey: Data
    /// Last known addresses, freshest first.
    var endpoints: [Endpoint]
    var deviceID: UUID
}

struct Vault: Sendable {
    let store: any SecretStore

    /// This phone's long-term key, made on first use. Nil when the keychain refuses it: pairing then fails rather than run on a key it cannot keep.
    func identity() -> Identity? {
        if let raw = store.read("identity"), let identity = try? Identity(rawRepresentation: raw) { return identity }
        let fresh = Identity()
        return store.write(fresh.rawRepresentation, account: "identity") ? fresh : nil
    }

    func mac() -> PairedMac? { store.read("mac").flatMap { try? JSONDecoder().decode(PairedMac.self, from: $0) } }

    @discardableResult
    func save(_ mac: PairedMac) -> Bool { (try? JSONEncoder().encode(mac)).map { store.write($0, account: "mac") } ?? false }

    func forget() { store.remove("mac"); store.remove("outbox") }

    /// What was written while offline. Kept in the keychain with the keys, since it is the person's own words.
    func outbox() -> Outbox { store.read("outbox").flatMap { try? JSONDecoder().decode(Outbox.self, from: $0) } ?? Outbox() }
    func save(_ outbox: Outbox) { if let data = try? JSONEncoder().encode(outbox) { store.write(data, account: "outbox") } }
}
