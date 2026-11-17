import ApplicationServices
import AppKit

/// Whether an app has a window with unsaved changes, from the window's `AXEdited` flag. Quitting such an app asks even on Auto.
public enum UnsavedWork {
    /// Windows with unsaved changes across every running copy of the app. Zero when the app is not running or does not publish the flag. O(windows).
    public static func windows(bundleID: String) -> Int {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).reduce(0) { $0 + windows(of: $1) }
    }

    /// Windows with unsaved changes in the running apps a shell word names: a process id, a bundle ID or part of an app's name. Zero for a word that names no app. O(apps + windows).
    public static func openEdits(matching word: String) -> Int {
        let want = word.lowercased()
        return NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular && (Int32(want) == app.processIdentifier || app.bundleIdentifier?.lowercased() == want || (want.count >= 3 && app.localizedName?.lowercased().contains(want) == true))
        }.reduce(0) { $0 + windows(of: $1) }
    }

    private static func windows(of app: NSRunningApplication) -> Int {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var list: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &list) == .success, let windows = list as? [AXUIElement] else { return 0 }
        return windows.filter { window in
            var edited: CFTypeRef?
            return AXUIElementCopyAttributeValue(window, kAXEditedAttribute as CFString, &edited) == .success && (edited as? Bool) == true
        }.count
    }
}

/// `ComputerSafety`'s wording checks for the tools outside this module, which judge a command name, a button label or a script.
public enum ActionText {
    public static func isPayment(_ texts: [String]) -> Bool { ComputerSafety.isPayment(texts) }
    public static func isQuit(_ texts: [String]) -> Bool { ComputerSafety.isQuit(texts) }
}
