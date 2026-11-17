import ApplicationServices
import Foundation

/// Apps where one wrong click can expose a credential or move money. Acting in one asks on every call: the approval mode and an
/// "Always allow" never cover it. Terminals, Script Editor, Automator and Shortcuts count, since they run commands. Matching is by whole words of the bundle ID and the app name, so "chase" does not match "purchase".
/// Browser tabs are out of scope: only the app a window belongs to is judged.
public struct SensitiveAppList: Sendable {
    /// Lowercased bundle IDs the user added in Settings.
    private let extra: Set<String>

    public init(extra: [String] = []) { self.extra = Set(extra.map { $0.lowercased() }) }

    /// Lowercased bundle IDs that are always covered.
    static let builtIn: Set<String> = [
        "com.apple.passwords", "com.apple.securityagent", "com.apple.keychainaccess", "com.apple.loginwindow", "com.apple.screensaver.engine",
        "com.1password.1password", "com.1password.1password7", "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx", "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal",
        "com.lastpass.lastpass", "org.keepassxc.keepassxc"
    ]

    private static let markers: [[String]] = [
        "1password", "bitwarden", "dashlane", "lastpass", "keepass", "keepassxc", "keychain access",
        "bank", "banking", "wallet", "brokerage", "crypto", "coinbase", "binance", "kraken", "ledger live", "trezor", "exodus", "metamask",
        "robinhood", "schwab", "fidelity", "etrade", "e trade", "vanguard", "interactive brokers", "trader workstation", "thinkorswim", "webull",
        "wealthfront", "betterment", "paypal", "venmo", "revolut", "wells fargo", "wellsfargo", "bank of america", "bankofamerica", "chase", "capital one", "capitalone"
    ].map(Self.words)

    /// Apps that run commands or scripts. Shell apps share `ComputerSafety`'s list; Shortcuts can run a shell script too.
    private static let scriptingApps: Set<String> = ["com.apple.shortcuts"]

    private static let settingsApps: Set<String> = ["com.apple.systempreferences"]
    /// Sidebar identifiers (lowercased) of the System Settings sections that grant Rick or another app control of the Mac. They do not change with the display language.
    private static let paneIdentifiers: Set<String> = ["com.apple.settings.privacyandsecurity", "com.apple.settings.accessibility"]
    /// English titles of the same panes, for when the sidebar cannot be read. macOS 27 titles the Accessibility permission pane "Device Control and Data Access".
    private static let panes: [[String]] = ["privacy", "security", "full disk access", "accessibility", "input monitoring", "screen recording", "device control and data access", "password", "passwords"].map(Self.words)

    public func covers(bundleID: String, name: String) -> Bool {
        let id = bundleID.lowercased()
        return extra.contains(id) || Self.builtIn.contains(id)
            || Self.scriptingApps.contains(id) || ComputerSafety.isShellApp(id) || Self.matches(Self.markers, in: bundleID + " " + name)
    }

    /// Why this app asks even on Auto, or nil for one that only asks every time (Terminal, Script Editor, Shortcuts). An app the user added counts, since they asked for it.
    public func alwaysAskReason(bundleID: String, name: String) -> String? {
        let id = bundleID.lowercased()
        let folded = (bundleID + " " + name).folded
        if Self.vaultWords.contains(where: folded.contains) { return String(localized: "Password manager", bundle: .module, comment: "Why an approval card is shown even on Auto, before the app's name") }
        if Self.builtIn.contains(id) || Self.matches(Self.markers, in: bundleID + " " + name) { return String(localized: "Banking or security app", bundle: .module, comment: "Why an approval card is shown even on Auto, before the app's name") }
        return extra.contains(id) ? String(localized: "App you marked sensitive", bundle: .module, comment: "Why an approval card is shown even on Auto, before the app's name") : nil
    }

    private static let vaultWords = ["1password", "onepassword", "bitwarden", "dashlane", "lastpass", "keepass", "keychain", "com.apple.passwords"]

    /// A page host that is a bank, broker or crypto site by the same name markers, or that is, or sits under, a host the user added.
    func coversHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return extra.contains { host == $0 || host.hasSuffix("." + $0) } || Self.matches(Self.markers, in: host)
    }

    static func isSettings(_ bundleID: String) -> Bool { settingsApps.contains(bundleID.lowercased()) }

    /// A System Settings window showing a privacy or security pane. An app already covered asks at the app level instead.
    /// `sidebarIDs` (see `SettingsPane`) decide in any language; the English title is the fallback when they could not be read.
    func coversPane(bundleID: String, title: String, sidebarIDs: [String] = []) -> Bool {
        Self.isSettings(bundleID) && (sidebarIDs.contains { Self.paneIdentifiers.contains($0.lowercased()) } || Self.matches(Self.panes, in: title))
    }

    /// A window the capture cuts out wherever it sits: System Settings showing a privacy pane, or whose title is unreadable (fail closed).
    func hidesWindow(bundleID: String, title: String?) -> Bool {
        Self.isSettings(bundleID) && title.map { coversPane(bundleID: bundleID, title: $0) } != false
    }

    private static func words(_ text: String) -> [String] { text.folded.split { !$0.isLetter && !$0.isNumber }.map(String.init) }

    /// O(n * m) for n words and m markers, both small.
    private static func matches(_ phrases: [[String]], in text: String) -> Bool {
        let haystack = words(text)
        return phrases.contains { phrase in
            haystack.indices.contains { haystack[$0...].starts(with: phrase) }
        }
    }
}

/// Reads which section of System Settings is open. The window title is localized and the window's own identifier is always "Main", but the
/// sidebar button of the selected section has an AXIdentifier such as `com.apple.settings.privacyAndSecurity` that is the same in every language.
enum SettingsPane {
    static let sidebar = "com.apple.settings.sidebar.collectionView"

    /// AXIdentifiers of the selected sidebar items, or none when the sidebar is not found within `limit` elements. O(limit + sidebar rows).
    static func selectedSidebarIDs(in app: any ComputerElement, limit: Int = 600) -> [String] {
        var pending = app.elements(kAXWindowsAttribute).reversed().map { $0 }
        var seen = 0
        while let element = pending.popLast(), seen < limit {
            seen += 1
            if element.node().identifier == sidebar { return selected(in: element) }
            pending.append(contentsOf: element.children().reversed())
        }
        return []
    }

    /// The selection sits on the cell of a row, and the button inside it carries the identifier.
    private static func selected(in outline: any ComputerElement) -> [String] {
        func isSelected(_ element: any ComputerElement) -> Bool { element.text(kAXSelectedAttribute) == "1" }
        return outline.children().flatMap { row in
            let rowSelected = isSelected(row)
            return row.children().filter { rowSelected || isSelected($0) }.flatMap { cell in cell.children().map { $0.node().identifier }.filter { !$0.isEmpty } }
        }
    }
}
