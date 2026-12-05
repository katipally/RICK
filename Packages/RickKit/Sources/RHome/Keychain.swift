import Foundation
import Security
import Synchronization

/// Generic-password items under one service. API keys live here and nowhere else.
/// Under XCTest or an isolated debug launch the items live in memory, so the person's login Keychain is never read or written.
/// A synchronizable Keychain keeps its items in iCloud Keychain, in the group the Mac and iPhone apps share. A build without that entitlement, or a Mac item saved before sync existed, still works from the local Keychain.
public struct Keychain: Sendable {
    public let service: String
    private let accessGroup: String?
    private let synchronizable: Bool
    private let memory: MemoryItems?
    private var followsPhoneSetting = false

    /// `.local` is the item this type always kept: the file Keychain on the Mac, this device's own item on iOS.
    private enum Store: Equatable { case synchronized(group: String?), local }

    private static let refusalLogged = Mutex(false)

    private final class MemoryItems: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: String] = [:]
    }

    /// `inMemory: false` is for the one opt-in test of the real Keychain.
    public init(service: String, accessGroup: String? = nil, synchronizable: Bool = false, inMemory: Bool = TestRun.isActive || TestRun.isolated) {
        self.service = service
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
        memory = inMemory ? MemoryItems() : nil
    }

    public struct Failure: Error, LocalizedError {
        public let status: OSStatus
        public var errorDescription: String? {
            let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
            return "The Keychain refused the request: \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)."
        }
    }

    /// In order of preference: the shared group, this build's default group, then on the Mac the item saved before sync existed.
    private var synchronizedStores: [Store] {
        var stores: [Store] = [.synchronized(group: accessGroup)]
        if accessGroup != nil { stores.append(.synchronized(group: nil)) }
        #if os(macOS)
        stores.append(.local)
        #endif
        return stores
    }

    /// Where a save goes: only the local item unless sync is on.
    private var stores: [Store] { synchronizable || (followsPhoneSetting && Self.syncsKeys) ? synchronizedStores : [.local] }

    /// Where a read or delete looks. A key that arrived from the iPhone stays visible, and a disconnect still clears it, while the Mac setting is off.
    private var lookupStores: [Store] { synchronizable || followsPhoneSetting ? synchronizedStores : [.local] }

    private func query(_ account: String, in store: Store) -> [CFString: Any] {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        guard case .synchronized(let group) = store else { return query }
        var synchronized = query.merging([kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: kSecAttrSynchronizableAny]) { $1 }
        if let group { synchronized[kSecAttrAccessGroup] = group }
        return synchronized
    }

    /// Asks each store in turn until one answers. A store this build has no entitlement for passes the call on. With `skipsEmpty`, a synchronized store that has no such item passes it on to the local one.
    /// One to three `SecItem` calls, O(1).
    private func attempt(skipsEmpty: Bool = false, in only: [Store]? = nil, _ perform: (Store) -> OSStatus) -> OSStatus {
        var status = errSecMissingEntitlement
        var empty = false
        for store in only ?? stores {
            if empty, store != .local { continue }
            status = perform(store)
            switch status {
            case errSecMissingEntitlement where store != .local:
                if Self.refusalLogged.withLock({ let first = !$0; $0 = true; return first }) { RickLog.info("This build has no entitlement for the shared Keychain group, so keys use the local Keychain.") }
            case errSecItemNotFound where skipsEmpty && store != .local: empty = true
            default: return status
            }
        }
        return status
    }

    public func read(_ account: String) throws -> String? {
        if let memory { return memory.lock.withLock { memory.values[account] } }
        var item: CFTypeRef?
        let status = attempt(skipsEmpty: true, in: lookupStores) { SecItemCopyMatching(query(account, in: $0).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &item) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Replaces any earlier value. A plain Keychain keeps the item readable only while the device is unlocked and never syncs it to iCloud.
    /// A synchronizable one makes it readable after the first unlock and syncs it; that is the only accessibility iCloud Keychain accepts besides `WhenUnlocked`.
    /// `accessible` such as `kSecAttrAccessibleAfterFirstUnlock` lets a background process read it while the screen is locked, and it applies to an existing item too.
    public func save(_ value: String, for account: String, accessible: CFString? = nil) throws {
        if let memory { return memory.lock.withLock { memory.values[account] = value } }
        let status = attempt { upsert(Data(value.utf8), for: account, accessible: accessible, in: $0) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    private func upsert(_ value: Data, for account: String, accessible: CFString?, in store: Store) -> OSStatus {
        let target = query(account, in: store)
        var changes: [CFString: Any] = [kSecValueData: value]
        if let accessible { changes[kSecAttrAccessible] = accessible }
        let update = SecItemUpdate(target as CFDictionary, changes as CFDictionary)
        guard update == errSecItemNotFound else { return update }
        changes[kSecAttrAccessible] = accessible ?? (store == .local ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleAfterFirstUnlock)
        if case .synchronized = store { changes[kSecAttrSynchronizable] = true }
        return SecItemAdd(target.merging(changes) { $1 } as CFDictionary, nil)
    }

    /// Removes every copy, so a key that was also kept locally cannot come back. Deleting a synchronizable item removes it from the person's other devices too.
    public func delete(_ account: String) throws {
        if let memory { return memory.lock.withLock { memory.values[account] = nil } }
        let statuses = lookupStores.map { SecItemDelete(query(account, in: $0) as CFDictionary) }
        if let failed = statuses.first(where: { $0 != errSecSuccess && $0 != errSecItemNotFound && $0 != errSecMissingEntitlement }) { throw Failure(status: failed) }
        guard statuses.contains(where: { $0 != errSecMissingEntitlement }) else { throw Failure(status: errSecMissingEntitlement) }
    }
}

public extension Keychain {
    /// The group both apps list in `keychain-access-groups`, written into the Info.plist as `RickKeychainGroup`. Nil in tests, and in a build whose team prefix did not expand.
    static let sharedGroup: String? = (Bundle.main.object(forInfoDictionaryKey: "RickKeychainGroup") as? String).flatMap { $0.isEmpty || $0.contains("$(") ? nil : $0 }

    /// Where API keys live so the Mac and the iPhone see the same ones.
    static func shared(service: String) -> Keychain { Keychain(service: service, accessGroup: sharedGroup, synchronizable: true) }

    private static let macSyncsKeys = Mutex(false)

    /// Whether `keys(service:)` uses iCloud Keychain. Always on the iPhone, which has nowhere else to keep a key. On the Mac only while the person has the iPhone setting on, so whoever owns the settings file sets it.
    static var syncsKeys: Bool {
        get {
            #if os(macOS)
            return macSyncsKeys.withLock { $0 }
            #else
            return true
            #endif
        }
        set { macSyncsKeys.withLock { $0 = newValue } }
    }

    /// The Keychain for an API key. It reads `syncsKeys` on every call, so a copy held for a long time follows the setting too. Off, it is exactly `Keychain(service:)`.
    static func keys(service: String) -> Keychain {
        var keychain = Keychain(service: service, accessGroup: sharedGroup)
        keychain.followsPhoneSetting = true
        return keychain
    }

    enum Copy: Sendable, Equatable { case copied, alreadySynchronized, noLocalItem, unavailable }

    /// Called on a `shared` Keychain: puts the item `local` holds for `account` into iCloud Keychain, unless that already has one (which may be newer). `local` is only read, so the old
    /// item stays. `unavailable` when this build has no entitlement for iCloud Keychain. Never logs the value. At most four `SecItem` calls, O(1).
    func copyToSynchronized(_ account: String, from local: Keychain) throws -> Copy {
        guard memory == nil else { return .unavailable }
        guard let value = try local.read(account) else { return .noLocalItem }
        let synchronized = stores.filter { $0 != .local }
        let found = attempt(in: synchronized) { SecItemCopyMatching(query(account, in: $0) as CFDictionary, nil) }
        if found == errSecSuccess { return .alreadySynchronized }
        if found == errSecMissingEntitlement { return .unavailable }
        guard found == errSecItemNotFound else { throw Failure(status: found) }
        let saved = attempt(in: synchronized) { upsert(Data(value.utf8), for: account, accessible: nil, in: $0) }
        if saved == errSecSuccess { return .copied }
        if saved == errSecMissingEntitlement { return .unavailable }
        throw Failure(status: saved)
    }
}
