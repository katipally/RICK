import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Security
import os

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

    /// Verified now: probes the Dock, which waits up to 0.5 s on another process. Call it off the main actor, or read `cached` or `await refreshed()` instead.
    public static var current: ComputerPermissions { cache.verify() }

    /// The grants as last verified, never waiting on another process: safe on the main actor, on every key press. The two system flags are read live, so a grant
    /// switched off is seen at once; a stale grant is known from the last probe, which reading this refreshes in the background once it is `refreshInterval` old.
    public static var cached: ComputerPermissions { cache.read() }

    /// `current`, probed off the main actor.
    public static func refreshed() async -> ComputerPermissions { await cache.refresh() }

    /// Verifies again whenever Rick comes to the front, which is where a person lands after switching a grant on in System Settings. Screen Recording turning up warms the screen reader.
    @MainActor public static func watch() {
        guard watching.withLock({ let first = !$0; $0 = true; return first }) else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in Task { _ = await refreshed() } }
        Task { _ = await refreshed() }
    }

    /// Posted when a verification finds either grant different from the one before. The driver's daemon reads the grants once, so it is restarted on this.
    public static let didChange = Notification.Name("rick.computer.permissionsChanged")

    /// Not measured: a stale grant is rare and a probe costs one request to the Dock.
    static let refreshInterval = Duration.seconds(10)
    private static let watching = OSAllocatedUnfairLock(initialState: false)
    static let cache = PermissionCache()

    /// A stale grant can leave AXIsProcessTrusted true while every AX call fails, so the flag alone is not believed.
    static func accessibilityWorks(trusted: Bool, probe: () -> AXError) -> Bool {
        trusted && ![.apiDisabled, .cannotComplete].contains(probe())
    }

    /// Asks the Dock for its role: it needs the grant and always answers. The system-wide focused-app query would fail with
    /// `cannotComplete` whenever the frontmost app, such as an Electron app, does not cooperate, and read as a stale grant.
    static func probeAccessibility() -> AXError {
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

/// The Accessibility probe remembered with the trust flag it was made under, so a grant switched off or on since is not judged by an older probe.
final class PermissionCache: Sendable {
    private struct Probe { var trusted: Bool; var works: Bool; var at: ContinuousClock.Instant }
    private struct State { var probe: Probe?; var refreshing = false; var granted: ComputerPermissions? }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let trusted: @Sendable () -> Bool
    private let probe: @Sendable () -> AXError
    private let screen: @Sendable () -> Bool
    private let screenGranted: @Sendable () -> Void
    private let interval: Duration

    init(trusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() }, probe: @escaping @Sendable () -> AXError = ComputerPermissions.probeAccessibility,
         screen: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() }, screenGranted: @escaping @Sendable () -> Void = { DesktopOCR.warm() },
         interval: Duration = ComputerPermissions.refreshInterval) {
        self.trusted = trusted; self.probe = probe; self.screen = screen; self.screenGranted = screenGranted; self.interval = interval
    }

    /// Two flag reads and a lock; never the probe itself.
    func read() -> ComputerPermissions {
        let flag = trusted()
        let (last, due) = state.withLock { held -> (Probe?, Bool) in
            let due = !held.refreshing && (held.probe.map { ContinuousClock.now - $0.at >= interval } ?? true)
            if due { held.refreshing = true }
            return (held.probe, due)
        }
        if due { Task.detached { [self] in _ = await refresh() } }
        return ComputerPermissions(accessibility: flag && (last.map { $0.trusted != flag || $0.works } ?? true), screenRecording: screen())
    }

    /// Probes now, on the calling thread. O(one request to the Dock), up to its 0.5 s timeout.
    func verify() -> ComputerPermissions {
        let flag = trusted()
        let works = ComputerPermissions.accessibilityWorks(trusted: flag, probe: probe)
        let granted = screen()
        let now = ComputerPermissions(accessibility: works, screenRecording: granted)
        let before = state.withLock { held -> ComputerPermissions? in
            defer { held.probe = Probe(trusted: flag, works: !flag || works, at: .now); held.granted = now }
            return held.granted
        }
        if granted { screenGranted() }
        if let before, before != now { NotificationCenter.default.post(name: ComputerPermissions.didChange, object: nil) }
        return now
    }

    @concurrent func refresh() async -> ComputerPermissions { verify() }
}
