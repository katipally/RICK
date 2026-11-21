import AppKit
import ApplicationServices
import Foundation

/// Whether a running app has a sheet or modal window open, which makes it stop answering AppleEvents.
public enum OpenSheets {
    /// Longest an app may take to answer the accessibility reads.
    static let axSeconds = 2.0

    /// False when the app is not running, Accessibility is off, or the app does not answer within `axSeconds`.
    public static func exist(bundleID: String) async -> Bool {
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
        return await (try? bounded(axSeconds) { pids.contains { hasBlockingSheet(pid: $0) } }) == true
    }

    /// Whether the app has a sheet on a window or a window that reports `AXModal`. False without Accessibility. O(windows), each read bounded by the messaging timeout.
    static func hasBlockingSheet(pid: pid_t, ax: any ComputerAX = SystemComputerAX()) -> Bool {
        ax.isTrusted && ax.application(pid: pid).elements(kAXWindowsAttribute).contains { !$0.elements("AXSheets").isEmpty || $0.text("AXModal") == "1" }
    }
}
