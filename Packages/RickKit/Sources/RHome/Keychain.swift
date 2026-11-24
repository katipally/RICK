import Foundation
import Security

/// Generic-password items under one service. API keys live here and nowhere else.
/// Under XCTest the items live in memory, so a test run never reads or writes the person's login Keychain.
public struct Keychain: Sendable {
    public let service: String
    private let memory: MemoryItems?

    private final class MemoryItems: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: String] = [:]
    }

    /// `inMemory: false` is for the one opt-in test of the real Keychain.
    public init(service: String, inMemory: Bool = TestRun.isActive) {
        self.service = service
        memory = inMemory ? MemoryItems() : nil
    }

    public struct Failure: Error, LocalizedError {
        public let status: OSStatus
        public var errorDescription: String? { "The Keychain refused the request: \((SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)")." }
    }

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    public func read(_ account: String) throws -> String? {
        if let memory { return memory.lock.withLock { memory.values[account] } }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Replaces any earlier value. By default the item is readable only while the Mac is unlocked and never syncs to iCloud.
    /// `accessible` such as `kSecAttrAccessibleAfterFirstUnlock` lets a background process read it while the screen is locked, and it applies to an existing item too.
    public func save(_ value: String, for account: String, accessible: CFString? = nil) throws {
        if let memory { return memory.lock.withLock { memory.values[account] = value } }
        var changes: [CFString: Any] = [kSecValueData: Data(value.utf8)]
        if let accessible { changes[kSecAttrAccessible] = accessible }
        let update = SecItemUpdate(query(account) as CFDictionary, changes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Failure(status: update) }
        changes[kSecAttrAccessible] = accessible ?? kSecAttrAccessibleWhenUnlocked
        let added = SecItemAdd(query(account).merging(changes) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw Failure(status: added) }
    }

    public func delete(_ account: String) throws {
        if let memory { return memory.lock.withLock { memory.values[account] = nil } }
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
