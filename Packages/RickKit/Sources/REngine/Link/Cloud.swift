import Foundation
import Security

/// Whether this build may use iCloud, which a phone away from the Mac's network needs for its offer and answer. CloudKit traps the process when its entitlement is missing,
/// so nothing may touch it until this says yes. An unsigned or development-signed build without the capability stays on the local network and `rick doctor` says so.
enum Cloud {
    static func isConfigured(entitlements: (String) -> Any? = Self.own) -> Bool {
        (entitlements("com.apple.developer.icloud-services") as? [String])?.contains("CloudKit") == true
    }

    static func own(_ name: String) -> Any? {
        SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, name as CFString, nil) }
    }

    static var doctor: String {
        isConfigured()
            ? "iCloud is set up for this build, but the path away from your network is not connected yet: phones reach this Mac on the same network only"
            : "this build has no iCloud entitlement, so phones reach this Mac on the same network only (docs/phone.md says how to turn iCloud on)"
    }
}
