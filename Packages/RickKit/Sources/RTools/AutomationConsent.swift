import AppKit
import ApplicationServices
import Foundation
import RChat

/// Whether macOS lets Rick script an app yet. The first AppleEvent to an app raises a system prompt that only the person can answer, so no tool sends one until `isGranted`; only `grant`, from a button the person presses, raises it.
public enum AutomationConsent: Sendable, Equatable {
    case granted, denied, undetermined
    /// The app is not running, so macOS cannot say. Scripting it launches it, and the prompt may come then.
    case unknown

    /// Raises the macOS prompt without a script and returns once it is answered, which may be never. Blocks its thread.
    public static let raisePrompt: @Sendable (String) -> Void = { bundleID in
        _ = AEDeterminePermissionToAutomateTarget(NSAppleEventDescriptor(bundleIdentifier: bundleID).aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), true)
    }

    private static let observedKey = "automationObservedGrants"

    /// The gate every AppleEvent sender checks first. Never prompts. A running app is granted when macOS says so; one that is not running cannot be asked, so it counts only if a grant was seen for it earlier. O(1).
    public static func isGranted(_ bundleID: String) -> Bool { granted(bundleID, state: state(of:), defaults: .standard) }

    static func granted(_ bundleID: String, state read: (String) -> AutomationConsent, defaults: UserDefaults) -> Bool {
        var seen = Set(defaults.stringArray(forKey: observedKey) ?? [])
        let current = read(bundleID)
        guard current != .unknown else { return seen.contains(bundleID) }
        let changed = current == .granted ? seen.insert(bundleID).inserted : seen.remove(bundleID) != nil
        if changed { defaults.set(seen.sorted(), forKey: observedKey) }
        return current == .granted
    }

    /// The only call that raises the macOS prompt. An app that is not running is launched hidden and left in the background, asked, and quit again if this call started it. True when Rick may now control the app.
    public static func grant(_ bundleID: String) async -> Bool {
        var launched: NSRunningApplication?
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.hides = true
            guard let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration) else { return false }
            launched = app
            for _ in 0..<40 where state(of: bundleID) == .unknown { try? await Task.sleep(for: .milliseconds(250)) }
        }
        defer { launched?.terminate() }
        await withCheckedContinuation { done in DispatchQueue.global().async { raisePrompt(bundleID); done.resume() } }
        return isGranted(bundleID)
    }

    /// Asks macOS without raising the prompt. The target must be running. O(1).
    public static func state(of bundleID: String) -> AutomationConsent {
        switch AEDeterminePermissionToAutomateTarget(NSAppleEventDescriptor(bundleIdentifier: bundleID).aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), false) {
        case 0: return .granted
        case -1743: return .denied
        // errAEEventWouldRequireUserConsent has no Swift constant.
        case -1744: return .undetermined
        default: return .unknown
        }
    }

    nonisolated(unsafe) private static let appReference = /\b(?:application|app)\s+(id\s+)?\\?"([^"\\]+)\\?"/.ignoresCase()
    nonisolated(unsafe) private static let processReference = /\bprocess\s+\\?"([^"\\]+)\\?"/.ignoresCase()
    nonisolated(unsafe) private static let dynamicTarget = /\b(?:application|app)\s+(?!id\b)[^"\\\s]|-l\s*JavaScript|\bApplication\(/.ignoresCase()

    /// The running app named by a bundle id or localized name.
    public static func bundleID(named name: String) -> String? {
        NSWorkspace.shared.runningApplications.first { $0.localizedName == name }?.bundleIdentifier
    }

    /// The apps a shell command's osascript names by `tell application "X"`, `tell app "X"`, `application id "X"` or a System Events `process "X"`, in the command and in the script it reads from a file, whatever the file is called.
    /// `uncertain` when a target cannot be known before it runs: a dynamic name, JXA, a shell expansion in the script, a script from a pipe or a redirect that is not a readable text file, a name no running app has.
    /// A script that names no app uses only StandardAdditions and is not uncertain. O(command + script bytes read + matches x running apps).
    static func targets(inShell command: String, directory: URL, bundleID resolve: (String) -> String? = AutomationConsent.bundleID(named:)) -> (apps: [(name: String, id: String)], uncertain: Bool) {
        guard command.contains("osascript") else { return ([], false) }
        var sources = [command], uncertain = false
        func read(_ file: String) {
            let path = (file as NSString).expandingTildeInPath
            let url = path.hasPrefix("/") ? URL(filePath: path) : URL(filePath: directory.path, directoryHint: .isDirectory).appending(path: path, directoryHint: .notDirectory)
            if let head = (try? FileHandle(forReadingFrom: url))?.readData(ofLength: 65_536), let text = String(data: head, encoding: .utf8) { sources.append(text) } else { uncertain = true }
        }
        for line in ShellParser(command).commands {
            guard let start = line.words.firstIndex(where: { ($0 as NSString).lastPathComponent == "osascript" }) else { continue }
            var args = line.words[(start + 1)...], file: String?, inline = false
            while let arg = args.popFirst() {
                if arg == "-e" { inline = true; _ = args.popFirst() } else if arg.hasPrefix("-") { if ["-l", "-s"].contains(arg) { _ = args.popFirst() } } else if file == nil { file = arg }
            }
            let reads = line.redirects.filter { $0.kind == .read }.map(\.target)
            if inline { file = nil }
            if let file { read(file) } else if !inline { if reads.isEmpty { uncertain = uncertain || !command.contains("<<") } else { reads.forEach(read) } }
            uncertain = uncertain || line.words.contains { $0.contains("$") || $0.contains("`") }
        }
        let text = sources.joined(separator: "\n")
        var apps: [(name: String, id: String)] = []
        func add(_ reference: String, id: String?) {
            guard let id else { uncertain = true; return }
            if !apps.contains(where: { $0.id == id }) { apps.append((reference, id)) }
        }
        for match in text.matches(of: appReference) { add(String(match.2), id: match.1 != nil ? String(match.2) : resolve(String(match.2))) }
        for match in text.matches(of: processReference) { add(String(match.1), id: resolve(String(match.1))) }
        return (apps, uncertain || text.contains(dynamicTarget))
    }

    /// Posted with `bundleIDKey` and `nameKey` when a tool met an app Rick may not control yet, so the app can show the person a grant card whose button calls `grant`.
    public static let needed = Notification.Name("RickAutomationNeeded")
    public static let bundleIDKey = "bundleID", nameKey = "name"

    /// System Settings > Privacy & Security > Automation, where a grant the person once refused is turned back on.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

    /// The result every sender returns instead of sending AppleEvents to an app Rick may not control, after asking the app to show the person a grant card for `bundleID`.
    /// `target` is the app the model should drive when that is not `app` itself.
    public static func notGrantedReply(_ app: String, bundleID: String, use target: String? = nil) -> String {
        ToolTrace.CallScope.current?.block()
        NotificationCenter.default.post(name: needed, object: nil, userInfo: [bundleIDKey: bundleID, nameKey: app])
        return "effect: automation_not_granted\nhint: " + notGrantedHint(app, use: target) + " Rick now shows the user a card to allow it: tell them, and wait for them before scripting \(app) again, or go on with the driver tools."
    }

    public static func notGrantedHint(_ app: String, use target: String? = nil) -> String {
        "Per-app control of \(app) is off, so nothing was run. Do this with the driver tools on \(target ?? app); it works on any app. The user can turn control on in Settings > Privacy > Speed up apps."
    }
}
