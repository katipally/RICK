import ApplicationServices
import AppKit

/// Whether an app has a window with unsaved changes, from the window's `AXEdited` flag. Quitting such an app asks even on Auto.
public enum UnsavedWork {
    /// Windows with unsaved changes across every running copy of the app. Zero when the app is not running or does not publish the flag. O(windows).
    public static func windows(bundleID: String) -> Int {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).reduce(0) { total, app in
            let root = AXUIElementCreateApplication(app.processIdentifier)
            var list: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &list) == .success, let windows = list as? [AXUIElement] else { return total }
            return total + windows.filter { window in
                var edited: CFTypeRef?
                return AXUIElementCopyAttributeValue(window, kAXEditedAttribute as CFString, &edited) == .success && (edited as? Bool) == true
            }.count
        }
    }
}

/// `ComputerSafety`'s wording checks for the tools outside this module, which judge a command name, a button label or a script.
public enum ActionText {
    public static func isPayment(_ texts: [String]) -> Bool { ComputerSafety.isPayment(texts) }
    public static func isQuit(_ texts: [String]) -> Bool { ComputerSafety.isQuit(texts) }
}
