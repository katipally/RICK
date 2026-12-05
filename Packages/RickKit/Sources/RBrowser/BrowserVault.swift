import Foundation
import RHome
import Security
import Synchronization

public struct VaultLogin: Sendable, Hashable {
    public let origin: String
    public let username: String
}

/// A saved login with its password. It prints as nothing, so it cannot reach a log or a tool result by accident.
struct ImportedCredential: Sendable {
    let origin: String, username: String, password: String
}

public struct VaultCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let username: String
    let password: String
    public var description: String { "VaultCredential(redacted)" }
    public var debugDescription: String { description }
}

public struct VaultError: Error, LocalizedError, Sendable {
    let status: OSStatus
    public var errorDescription: String? {
        let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
        return "The Keychain refused the request: \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)."
    }
}

/// Saved logins, one Keychain internet password per site, username and account. They are the only place a password lives: never the database, a log, a file or the model.
/// Items are synchronizable, so iCloud Keychain carries them to the other device; the Mac and iPhone apps share `Keychain.sharedGroup` when the build has it. A build without that
/// entitlement keeps them in its own group (and on the Mac, the file Keychain), so they stay on this device. The site is matched exactly: scheme, host and port, https only.
public struct BrowserVault: Sendable {
    static let kind = "Rick saved login"
    private enum Place: Equatable { case synced(group: String?), local }
    private final class Memory: Sendable { let items = Mutex<[VaultLogin: String]>([:]) }
    private let memory: Memory?

    /// A test run keeps the items in memory, so it never touches the person's Keychain.
    public init(inMemory: Bool = TestRun.isActive || TestRun.isolated) { memory = inMemory ? Memory() : nil }

    /// `https://host` or `https://host:port`, lower case, nil for anything that is not an https address. A page address, a form action and a stored login all compare through this.
    public static func origin(of raw: String) -> String? {
        guard let parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let port = parts.port ?? 443
        return port == 443 ? "https://" + host : "https://\(host):\(port)"
    }

    private static func parts(_ origin: String) -> (host: String, port: Int)? {
        guard let url = URL(string: origin), let host = url.host(percentEncoded: false) else { return nil }
        return (host, url.port ?? 443)
    }

    /// In order of preference: the shared group, this build's default group, then on the Mac the file Keychain.
    private var places: [Place] {
        var places: [Place] = [.synced(group: Keychain.sharedGroup)]
        if Keychain.sharedGroup != nil { places.append(.synced(group: nil)) }
        #if os(macOS)
        places.append(.local)
        #endif
        return places
    }

    private func query(_ place: Place, origin: String? = nil, username: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassInternetPassword, kSecAttrDescription: Self.kind, kSecAttrProtocol: kSecAttrProtocolHTTPS]
        if let (host, port) = origin.flatMap(Self.parts) { query[kSecAttrServer] = host; query[kSecAttrPort] = port }
        if let username { query[kSecAttrAccount] = username }
        guard case .synced(let group) = place else { return query }
        query[kSecUseDataProtectionKeychain] = true
        query[kSecAttrSynchronizable] = kSecAttrSynchronizableAny
        if let group { query[kSecAttrAccessGroup] = group }
        return query
    }

    /// Stores each login, replacing the password of one that exists. Returns how many were stored. Blocking `SecItem` calls, so run it off the main actor. O(logins) calls.
    @discardableResult
    func save(_ credentials: [ImportedCredential]) throws -> Int {
        var saved = 0
        for credential in credentials {
            guard Self.parts(credential.origin) != nil, !credential.password.isEmpty else { continue }
            if let memory { memory.items.withLock { $0[VaultLogin(origin: credential.origin, username: credential.username)] = credential.password }; saved += 1; continue }
            var status = errSecMissingEntitlement
            for place in places {
                status = upsert(credential, in: place)
                if status != errSecMissingEntitlement { break }
            }
            guard status == errSecSuccess else { throw VaultError(status: status) }
            saved += 1
        }
        return saved
    }

    private func upsert(_ credential: ImportedCredential, in place: Place) -> OSStatus {
        let target = query(place, origin: credential.origin, username: credential.username)
        let value = Data(credential.password.utf8)
        let update = SecItemUpdate(target as CFDictionary, [kSecValueData: value] as CFDictionary)
        guard update == errSecItemNotFound else { return update }
        var added = target.merging([kSecValueData: value, kSecAttrLabel: "Rick: " + credential.origin, kSecAttrAccessible: kSecAttrAccessibleWhenUnlocked]) { $1 }
        if case .synced = place { added[kSecAttrSynchronizable] = true }
        return SecItemAdd(added as CFDictionary, nil)
    }

    /// Every saved login without its password, so listing never reads a secret. O(logins).
    public func logins() throws -> [VaultLogin] {
        let found = try memory.map { memory in memory.items.withLock { Set($0.keys) } } ?? Set(try rows(origin: nil, withPassword: false).map { VaultLogin(origin: $0.origin, username: $0.username) })
        return found.sorted { ($0.origin, $0.username) < ($1.origin, $1.username) }
    }

    /// The logins saved for exactly this site, without passwords, sorted by username.
    public func logins(for origin: String) throws -> [String] {
        try logins().filter { $0.origin == origin }.map(\.username)
    }

    /// One login with its password. A Mac may ask the person to unlock the Keychain.
    public func credential(origin: String, username: String) throws -> VaultCredential? {
        if let memory { return memory.items.withLock { $0[VaultLogin(origin: origin, username: username)] }.map { VaultCredential(username: username, password: $0) } }
        return try rows(origin: origin, username: username, withPassword: true).first.flatMap { row in row.password.map { VaultCredential(username: row.username, password: $0) } }
    }

    private func rows(origin: String?, username: String? = nil, withPassword: Bool) throws -> [(origin: String, username: String, password: String?)] {
        var found: [(origin: String, username: String, password: String?)] = []
        var answered = false
        for place in places {
            var request = query(place, origin: origin, username: username)
            request[kSecReturnAttributes] = true
            request[kSecMatchLimit] = kSecMatchLimitAll
            if withPassword { request[kSecReturnData] = true }
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            if status == errSecItemNotFound { answered = true; continue }
            if status == errSecMissingEntitlement { continue }
            guard status == errSecSuccess else { throw VaultError(status: status) }
            answered = true
            for item in result as? [[String: Any]] ?? [] {
                guard let host = item[kSecAttrServer as String] as? String, let account = item[kSecAttrAccount as String] as? String else { continue }
                let port = (item[kSecAttrPort as String] as? Int) ?? 443
                found.append((port == 443 ? "https://" + host : "https://\(host):\(port)", account, (item[kSecValueData as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }))
            }
        }
        if !answered { throw VaultError(status: errSecMissingEntitlement) }
        return found
    }

    /// Deletes every login Rick saved, here and in iCloud Keychain. Returns how many there were. O(logins).
    @discardableResult
    public func removeAll() throws -> Int {
        if let memory { return memory.items.withLock { let count = $0.count; $0 = [:]; return count } }
        let count = try logins().count
        var failed: OSStatus?
        for place in places {
            let status = SecItemDelete(query(place) as CFDictionary)
            if ![errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) { failed = status }
        }
        if let failed { throw VaultError(status: failed) }
        return count
    }
}
