import Foundation

extension CloudProvider {
    /// Whether the provider can be used now: a key is saved (a server that takes none needs only the OK) and the person agreed to send data to it.
    /// A key and an OK saved before connecting was one step count the same. O(1); `keyed` is the set Settings already holds, so no Keychain read.
    public func isConnected(keyed: Set<CloudProvider>, consent: ConsentLedger) -> Bool {
        consent.granted(self) && (!keyRequired || keyed.contains(self))
    }

    /// Saves the key and records the OK together. `setConsent` writes the OK where the app keeps it; if that fails the key goes back to what it was,
    /// so a failed connect leaves nothing half done. A blank key saves nothing, which is right only for a server that takes none.
    public func connect(key: String, keychain: Keychain = CloudProvider.keychain, setConsent: (Bool) throws -> Void) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty || !keyRequired else { throw CloudBlock.noKey(self) }
        let earlier = try keychain.read(rawValue)
        if !key.isEmpty { try keychain.save(key, for: rawValue) }
        do { try setConsent(true) } catch {
            if !key.isEmpty { if let earlier { try? keychain.save(earlier, for: rawValue) } else { try? keychain.delete(rawValue) } }
            throw error
        }
    }

    /// Withdraws the OK first, so nothing more is sent even if the Keychain then refuses to delete the key.
    public func disconnect(keychain: Keychain = CloudProvider.keychain, setConsent: (Bool) throws -> Void) throws {
        try setConsent(false)
        try keychain.delete(rawValue)
    }
}
