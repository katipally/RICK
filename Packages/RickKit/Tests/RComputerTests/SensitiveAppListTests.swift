import ApplicationServices
import Foundation
import RHome
import Testing
@testable import RComputer

@Suite struct SensitiveAppListTests {
    @Test func passwordManagersBanksBrokeragesAndCryptoAppsAreCoveredByIDOrName() {
        let list = SensitiveAppList()
        for (id, name) in [("com.1password.1password", "1Password 8"), ("com.bitwarden.desktop", "Bitwarden"), ("com.apple.keychainaccess", "Keychain Access"), ("com.apple.passwords", "Passwords"),
                           ("com.coinbase.desktop", "Coinbase"), ("io.trezor.TrezorSuite", "Trezor Suite"), ("com.x.y", "Ledger Live"), ("com.x.y", "Fidelity Investments"),
                           ("com.wellsfargo.app", "App"), ("com.x.y", "E*TRADE"), ("com.x.y", "Bank of America"), ("com.x.y", "My Bank"), ("com.x.y", "Crypto Wallet")] {
            #expect(list.covers(bundleID: id, name: name), "\(name)")
        }
    }

    @Test func appsThatRunCommandsAreCovered() {
        let list = SensitiveAppList()
        for id in ["com.apple.Terminal", "com.googlecode.iterm2", "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts", "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty"] {
            #expect(list.covers(bundleID: id, name: "App"), "\(id)")
        }
    }

    @Test func ordinaryAppsAndLookAlikeWordsAreNot() {
        let list = SensitiveAppList()
        for (id, name) in [("com.apple.Notes", "Notes"), ("com.apple.finder", "Finder"), ("com.x.purchases", "Purchase Tracker"), ("com.x.y", "Cryptomator"), ("com.apple.systempreferences", "System Settings"),
                           ("com.x.y", "Banker Chat Pro")] {
            #expect(!list.covers(bundleID: id, name: name), "\(name)")
        }
    }

    @Test func theUsersListAddsBundleIDsWithoutCaseMatters() {
        let list = SensitiveAppList(extra: ["com.Acme.Books"])
        #expect(list.covers(bundleID: "com.acme.books", name: "Books") && list.covers(bundleID: "COM.ACME.BOOKS", name: "Books"))
        #expect(!SensitiveAppList().covers(bundleID: "com.acme.books", name: "Books"))
    }

    @Test func onlySystemSettingsPanesThatGrantControlAreCovered() {
        let list = SensitiveAppList()
        for title in ["Privacy & Security", "Full Disk Access", "Accessibility", "Screen Recording", "Input Monitoring"] { #expect(list.coversPane(bundleID: "com.apple.systempreferences", title: title), "\(title)") }
        for title in ["Wi-Fi", "Displays", "General"] { #expect(!list.coversPane(bundleID: "com.apple.systempreferences", title: title), "\(title)") }
        #expect(!list.coversPane(bundleID: "com.apple.Notes", title: "Privacy & Security"))
    }

    @Test func theSelectedSidebarSectionDecidesWhateverLanguageTheTitleIsIn() {
        let list = SensitiveAppList()
        let settings = "com.apple.systempreferences"
        #expect(list.coversPane(bundleID: settings, title: "Datenschutz & Sicherheit", sidebarIDs: ["com.apple.settings.privacyAndSecurity"]))
        #expect(list.coversPane(bundleID: settings, title: "Voll­ständiger Festplattenzugriff", sidebarIDs: ["com.apple.settings.PRIVACYANDSECURITY"]))
        #expect(list.coversPane(bundleID: settings, title: "アクセシビリティ", sidebarIDs: ["com.apple.settings.accessibility"]))
        #expect(!list.coversPane(bundleID: settings, title: "WLAN", sidebarIDs: ["com.apple.settings.wifi"]))
        #expect(!list.coversPane(bundleID: "com.apple.Notes", title: "x", sidebarIDs: ["com.apple.settings.privacyAndSecurity"]))
        #expect(list.coversPane(bundleID: settings, title: "Privacy & Security", sidebarIDs: ["com.apple.settings.unknownFuturePane"]), "an unknown identifier falls back to the title")
        #expect(list.coversPane(bundleID: settings, title: "Device Control and Data Access"))
    }

    @Test func theSidebarSelectionIsReadFromTheSettingsAccessibilityTree() {
        func item(_ id: String, selected: Bool) -> FakeComputerElement {
            let cell = FakeComputerElement("AXCell", "", [FakeComputerElement("AXButton", identifier: id)])
            if selected { cell.setAttribute(kAXSelectedAttribute, "1") }
            return FakeComputerElement("AXRow", "", [cell])
        }
        func window(_ selection: String) -> FakeComputerElement {
            let outline = FakeComputerElement("AXOutline", identifier: SettingsPane.sidebar, [item("com.apple.settings.wifi", selected: selection == "wifi"),
                                                                                             item("com.apple.settings.privacyAndSecurity", selected: selection == "privacy")])
            let detail = FakeComputerElement("AXGroup", "", [FakeComputerElement("AXButton", identifier: "Full Disk Access_Navigator, 26")])
            return FakeComputerElement("AXWindow", "Datenschutz & Sicherheit", identifier: "Main",
                                       [FakeComputerElement("AXSplitGroup", "", [FakeComputerElement("AXGroup", "", [FakeComputerElement("AXScrollArea", "", [outline])]), detail])])
        }
        func app(_ selection: String) -> FakeComputerElement {
            let app = FakeComputerElement("AXApplication")
            app.setList(kAXWindowsAttribute, [window(selection)])
            return app
        }
        #expect(SettingsPane.selectedSidebarIDs(in: app("privacy")) == ["com.apple.settings.privacyAndSecurity"])
        #expect(SettingsPane.selectedSidebarIDs(in: app("wifi")) == ["com.apple.settings.wifi"])
        #expect(SettingsPane.selectedSidebarIDs(in: app("none")).isEmpty)
        #expect(SettingsPane.selectedSidebarIDs(in: FakeComputerElement("AXApplication")).isEmpty, "no window, no signal")
        #expect(SettingsPane.selectedSidebarIDs(in: app("privacy"), limit: 3).isEmpty, "a sidebar past the element limit is not read")
    }

    @Test func theSettingsKeyIsSensitiveAppsAndDefaultsToNone() throws {
        #expect(RickSettings().sensitiveApps.isEmpty)
        let settings = try RickSettings.decode(Data(#"{"sensitive_apps":["com.acme.books"]}"#.utf8))
        #expect(settings.sensitiveApps == ["com.acme.books"])
        #expect(String(decoding: try settings.encoded(), as: UTF8.self).contains("\"sensitive_apps\""))
    }

    @Test func theUsersAdditionsReachEveryCaptureCheck() {
        defer { SensitiveApps.useExtra { [] } }
        #expect(!SensitiveApps.covers(bundleID: "com.acme.books", name: "Books") && !SensitiveApps.contains(bundleID: "com.acme.books"))
        SensitiveApps.useExtra { ["com.Acme.Books"] }
        #expect(SensitiveApps.covers(bundleID: "com.acme.books", name: "Books") && SensitiveApps.contains(bundleID: "COM.ACME.BOOKS"))
        #expect(SensitiveApps.contains(bundleID: "com.1password.1password"))
    }
}
