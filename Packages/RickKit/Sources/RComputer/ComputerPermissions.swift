import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Security

/// Describes the actual process, so a similarly named copy in Settings is not
/// mistaken for this executable. It never reads or edits the privacy database.
public struct ComputerAppIdentity: Sendable {
    public let path: String
    public let bundleID: String
    public let adHoc: Bool?
    public let codeHash: String
    public let teamID: String

    public static var current: ComputerAppIdentity {
        var process: SecCode?
        var code: SecStaticCode?
        var information: CFDictionary?
        var info: [String: Any] = [:]
        if SecCodeCopySelf([], &process) == errSecSuccess, let process,
           SecCodeCopyStaticCode(process, [], &code) == errSecSuccess, let code,
           SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess {
            info = information as? [String: Any] ?? [:]
        }
        let flags = info[kSecCodeInfoFlags as String] as? NSNumber
        return ComputerAppIdentity(path: Bundle.main.bundleURL.path,
            bundleID: Bundle.main.bundleIdentifier ?? "unknown",
            adHoc: flags.map { $0.uint32Value & SecCodeSignatureFlags.adhoc.rawValue != 0 },
            codeHash: (info[kSecCodeInfoUnique as String] as? Data)?.map { String(format: "%02x", $0) }.joined() ?? "unknown",
            teamID: info[kSecCodeInfoTeamIdentifier as String] as? String ?? "")
    }
    public var signingSummary: String {
        switch adHoc {
        case true: "Ad-hoc signed; rebuilding can invalidate saved privacy grants. Run scripts/configure-signing.sh and rebuild."
        case false: "Certificate signed" + (teamID.isEmpty ? "." : " (team \(teamID)).")
        case nil: "Signing identity could not be inspected."
        }
    }
}

/// Live status of the two privacy grants computer use depends on.
public struct ComputerPermissions: Sendable, Equatable {
    public var accessibility: Bool
    public var screenRecording: Bool

    public init(accessibility: Bool, screenRecording: Bool) {
        self.accessibility = accessibility; self.screenRecording = screenRecording
    }

    public static var current: ComputerPermissions {
        ComputerPermissions(accessibility: accessibilityWorks(trusted: AXIsProcessTrusted(), probe: probeAccessibility), screenRecording: screenRecordingWorks)
    }

    public static var screenRecordingWorks: Bool { CGPreflightScreenCaptureAccess() }

    /// A stale grant can leave AXIsProcessTrusted true while every AX call fails, so the flag alone is not believed.
    static func accessibilityWorks(trusted: Bool, probe: () -> AXError) -> Bool {
        trusted && ![.apiDisabled, .cannotComplete].contains(probe())
    }

    /// Asks the Dock for its role: it needs the grant and always answers. The system-wide focused-app query would fail with
    /// `cannotComplete` whenever the frontmost app, such as an Electron app, does not cooperate, and read as a stale grant.
    private static func probeAccessibility() -> AXError {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: KnownApps.dock).first else { return .success }
        let element = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
    }

    public static let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    public static let screenRecordingSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    public static let inputMonitoringSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!

    /// Optional: Rick watches the keyboard only while it drives an app with the user's own mouse and keyboard, to stop when the user takes over. Without it
    /// the mouse still takes over, by where the pointer is. Reads the grant without asking.
    public static var inputMonitoring: Bool { CGPreflightListenEventAccess() }

    public static func requestInputMonitoring() { _ = CGRequestListenEventAccess() }

    /// Shows the system prompt once; a previously denied grant needs the Settings pane.
    public static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    public static func requestScreenRecording() { _ = CGRequestScreenCaptureAccess() }

    static let accessibilityMessage = "Accessibility access is off for Rick. Tell the user to turn Rick on in System Settings > Privacy & Security > Accessibility (Rick Settings > Privacy opens it), then retry."
    static let screenRecordingMessage = "Screen Recording access is off for Rick. Tell the user to turn Rick on in System Settings > Privacy & Security > Screen & System Audio Recording (Rick Settings > Privacy opens it), restart Rick if macOS asks, then retry."
}
