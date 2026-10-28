import ApplicationServices
import CoreGraphics
import Foundation

/// Live status of the two privacy grants computer use depends on.
public struct ComputerPermissions: Sendable, Equatable {
    public var accessibility: Bool
    public var screenRecording: Bool

    public init(accessibility: Bool, screenRecording: Bool) {
        self.accessibility = accessibility; self.screenRecording = screenRecording
    }

    public static var current: ComputerPermissions {
        ComputerPermissions(accessibility: AXIsProcessTrusted(), screenRecording: CGPreflightScreenCaptureAccess())
    }

    public static let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    public static let screenRecordingSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    /// Shows the system prompt once; a previously denied grant needs the Settings pane.
    public static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    public static func requestScreenRecording() { _ = CGRequestScreenCaptureAccess() }

    static let accessibilityMessage = "Accessibility access is off for Rick. Tell the user to turn Rick on in System Settings > Privacy & Security > Accessibility (Rick Settings > Permissions opens it), then retry."
    static let screenRecordingMessage = "Screen Recording access is off for Rick. Tell the user to turn Rick on in System Settings > Privacy & Security > Screen & System Audio Recording (Rick Settings > Permissions opens it), restart Rick if macOS asks, then retry."
}
