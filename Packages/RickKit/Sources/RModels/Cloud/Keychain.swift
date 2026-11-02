import Foundation
import Security

/// Generic-password items under one service. API keys live here and nowhere else.
public struct Keychain: Sendable {
    public let service: String
    public init(service: String) { self.service = service }

    public struct Failure: Error, LocalizedError {
        public let status: OSStatus
        public var errorDescription: String? { "The Keychain refused the request: \((SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)")." }
    }

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    public func read(_ account: String) throws -> String? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Replaces any earlier value. The item is readable only while the Mac is unlocked and never syncs to iCloud.
    public func save(_ value: String, for account: String) throws {
        let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData: Data(value.utf8)] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Failure(status: update) }
        let added = SecItemAdd(query(account).merging([kSecValueData: Data(value.utf8), kSecAttrAccessible: kSecAttrAccessibleWhenUnlocked]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw Failure(status: added) }
    }

    public func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
