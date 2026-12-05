import Foundation
#if os(macOS)
import Security
#elseif targetEnvironment(simulator)
import MachO
#endif

/// Whether this process may use CloudKit. `CKContainer(identifier:)` without the entitlement raises an Objective-C exception that Swift cannot catch, so every code path that builds one asks here first.
public enum CloudKitEntitlement {
    /// iOS has no public way to read its own entitlements. A device build cannot run unsigned, so it is assumed granted; a Simulator build carries its entitlements in the executable's `__TEXT,__entitlements` section, which an unsigned build lacks.
    public static let isGranted: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String],
              services.contains("CloudKit") || services.contains("*") else {
            RickLog.info("CloudKit is off: this build has no CloudKit entitlement")
            return false
        }
        return true
        #elseif targetEnvironment(simulator)
        var size: UInt = 0
        guard let header = _dyld_get_image_header(0),
              let section = getsectiondata(UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self), "__TEXT", "__entitlements", &size),
              String(decoding: UnsafeBufferPointer(start: section, count: Int(size)), as: UTF8.self).contains("<string>CloudKit</string>") else {
            RickLog.info("CloudKit is off: this build has no CloudKit entitlement")
            return false
        }
        return true
        #else
        return true
        #endif
    }()

    /// Which CloudKit database this build reads and writes. Records in one environment are invisible to the other, so a Debug Mac and a TestFlight iPhone never meet. Nil when it cannot be told.
    public static let environment: CloudKitEnvironment? = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        func value(_ key: String) -> String? { SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? String }
        return value("com.apple.developer.icloud-container-environment").flatMap { CloudKitEnvironment(rawValue: $0.lowercased()) }
            ?? value("com.apple.developer.aps-environment").flatMap(CloudKitEnvironment.init(rawValue:))
        #else
        // iOS cannot read its entitlements. A development or ad hoc install carries its profile, whose push environment follows the CloudKit one; an App Store or TestFlight install carries none.
        #if targetEnvironment(simulator)
        return .development
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url) else { return .production }
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>"),
              let plist = try? PropertyListSerialization.propertyList(from: Data(text[start.lowerBound..<end.upperBound].utf8), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return nil }
        return (entitlements["aps-environment"] as? String).flatMap(CloudKitEnvironment.init(rawValue:))
        #endif
        #endif
    }()
}

public enum CloudKitEnvironment: String, Sendable {
    case development, production
}
