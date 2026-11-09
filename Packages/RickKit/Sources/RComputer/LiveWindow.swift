import AppKit
import Foundation
import RChat

/// One still of the window a delegated task is working in, for the inbox's live view.
public enum LiveWindow {
    public struct Shot: Sendable {
        public let png: Data
        public let appName: String?
    }

    /// Longest side of a live still. The view is a glance, so it costs far less than the model's own screenshots.
    public static let defaultMaxEdge = 960

    /// Captures the window's own pixels through the same path the task reads with, so a window another one covers still shows, and a password manager or sign-in screen never does.
    /// Needs Screen Recording. Throws a short, readable reason otherwise, or when the window has closed.
    public static func shot(of target: TaskControl.Target, maxEdge: Int = defaultMaxEdge) async throws -> Shot {
        let shot = try await WindowCapture.capture(windowID: target.windowID, maxEdge: maxEdge)
        return Shot(png: shot.png, appName: NSRunningApplication(processIdentifier: target.pid)?.localizedName)
    }
}
