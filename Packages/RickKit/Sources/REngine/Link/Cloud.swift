import Foundation
import RHome
import RLink
import Security

/// Whether this build may use iCloud, which a phone away from the Mac's network needs for its offer and answer. CloudKit traps the process when its entitlement is missing,
/// so nothing may touch it until this says yes. An unsigned or development-signed build without the capability stays on the local network and `rick doctor` says so.
enum Cloud {
    static func isConfigured(entitlements: (String) -> Any? = Self.own) -> Bool {
        (entitlements("com.apple.developer.icloud-services") as? [String])?.contains("CloudKit") == true
    }

    /// The relay on the container the phone uses, or nil when this build does not carry that container, which is the only case where creating it would trap.
    static func relay(entitlements: (String) -> Any? = Self.own) -> CloudRelay? {
        guard isConfigured(entitlements: entitlements), (entitlements("com.apple.developer.icloud-container-identifiers") as? [String])?.contains(Relay.containerID) == true else { return nil }
        return CloudRelay(containerID: Relay.containerID)
    }

    static func own(_ name: String) -> Any? {
        SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, name as CFString, nil) }
    }

    static func doctor(_ relay: (any RelayChannel)?) async -> DoctorCheck {
        guard let relay else { return DoctorCheck("phone away from home", .warn, "iCloud not configured (LAN only)") }
        switch await relay.account() {
        case .available: return DoctorCheck("phone away from home", .ok, "iCloud ready")
        case .signedOut: return DoctorCheck("phone away from home", .warn, "iCloud account not signed in on this Mac (LAN only)")
        case .restricted: return DoctorCheck("phone away from home", .warn, "iCloud is restricted on this Mac (LAN only)")
        case .unavailable(let why): return DoctorCheck("phone away from home", .warn, "iCloud unavailable: \(why) (LAN only)")
        }
    }
}
