import Foundation
import RHome

/// Copies the API keys a Mac saved in its own Keychain before the iPhone existed into iCloud Keychain, so the phone can use them. It only copies: the old items stay where they are.
public enum KeychainMigration {
    /// The accounts one service holds, such as every `CloudProvider` raw value under the provider-keys service. The caller lists them because RSync does not know the model layer.
    public struct Source: Sendable, Equatable {
        public let service: String
        public let accounts: [String]
        public init(service: String, accounts: [String]) { self.service = service; self.accounts = accounts }
    }

    public struct Report: Sendable, Equatable {
        public var copied = 0
        /// `service/account` of every old local item that still exists next to an iCloud copy. Names only, never a value.
        public var leftLocal: [String] = []
    }

    /// Mac only, and only while `phoneEnabled` is on; anywhere else it returns an empty report without touching the Keychain. A key iCloud Keychain already holds is not overwritten, so running it
    /// again changes nothing. A build with no iCloud Keychain entitlement stops after the first answer and copies nothing. Blocking `SecItem` calls, so run it off the main actor.
    /// O(items), at most four `SecItem` calls each.
    @discardableResult
    public static func run(_ sources: [Source], phoneEnabled: Bool) -> Report {
        #if os(macOS)
        var report = Report()
        guard phoneEnabled else { return report }
        for source in sources {
            let synchronized = Keychain.shared(service: source.service), local = Keychain(service: source.service)
            for account in source.accounts {
                switch try? synchronized.copyToSynchronized(account, from: local) {
                case .copied?: report.copied += 1; report.leftLocal.append("\(source.service)/\(account)")
                case .alreadySynchronized?: report.leftLocal.append("\(source.service)/\(account)")
                case .unavailable?: return report
                case .noLocalItem?, nil: break
                }
            }
        }
        return report
        #else
        return Report()
        #endif
    }
}
