import CloudKit
import Foundation
import RHome
#if os(macOS)
import Security
#endif

/// Reads the iCloud account through a container that is only built when a question is asked, never at launch and never by an initializer.
public struct LiveSyncAccount: SyncAccountProviding {
    private let container: @Sendable () -> CKContainer

    public init(container: @escaping @Sendable () -> CKContainer = { CKContainer(identifier: SyncZone.containerID) }) {
        self.container = container
    }

    public func status() async -> SyncUnavailable? {
        // Building a container without the entitlement raises an Objective-C exception that Swift cannot catch.
        guard Self.hasEntitlement else {
            RickLog.notice("iCloud sync is off: this build has no CloudKit entitlement")
            return .couldNotDetermine
        }
        do {
            switch try await container().accountStatus() {
            case .available: return nil
            case .noAccount: return .noAccount
            case .restricted: return .restricted
            case .temporarilyUnavailable: return .temporarilyUnavailable
            case .couldNotDetermine: return .couldNotDetermine
            @unknown default: return .couldNotDetermine
            }
        } catch {
            RickLog.error("Could not read the iCloud account status: \(RickLog.kind(error), privacy: .public)")
            return .couldNotDetermine
        }
    }

    public func userRecordName() async throws -> String { try await container().userRecordID().recordName }

    /// Yields once per `CKAccountChanged`, newest wins. The notification only arrives after a container exists, which `status()` makes.
    public var changes: AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watcher = Task {
                for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged) { continuation.yield() }
            }
            continuation.onTermination = { _ in watcher.cancel() }
        }
    }

    /// iOS has no public way to read its own entitlements, so a signed build is assumed there and `-RickSync off` covers an unsigned one.
    private static let hasEntitlement: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String] else { return false }
        return services.contains("CloudKit") || services.contains("*")
        #else
        return true
        #endif
    }()
}
