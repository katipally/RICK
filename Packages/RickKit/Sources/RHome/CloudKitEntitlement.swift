import Foundation
#if os(macOS)
import Security
#endif

/// Whether this process may use CloudKit. `CKContainer(identifier:)` without the entitlement raises an Objective-C exception that Swift cannot catch, so every code path that builds one asks here first.
public enum CloudKitEntitlement {
    /// iOS has no public way to read its own entitlements, so a signed build is assumed there and `-RickSync off` covers an unsigned one.
    public static let isGranted: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String],
              services.contains("CloudKit") || services.contains("*") else {
            RickLog.info("CloudKit is off: this build has no CloudKit entitlement")
            return false
        }
        return true
        #else
        return true
        #endif
    }()
}
