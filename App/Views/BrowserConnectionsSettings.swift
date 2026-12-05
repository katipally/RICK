import AppKit
import RHome
import RTools
import SwiftUI

/// One switch per installed browser: only a browser switched on here has its sign-ins copied for Rick's own browser window.
struct BrowserConsentView: View {
    @Bindable var core: RickCore
    @State private var installed: [String]?
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let installed {
                if installed.isEmpty {
                    RickEmptyState(inline: "No supported browser is installed, so there are no sign-ins to copy. Rick can download one for its own use.")
                }
                let agreed = core.consentedBrowsers(installed: installed)
                ForEach(installed, id: \.self) { name in
                    Toggle(isOn: Binding(get: { agreed.contains(name) }, set: { value in
                        report.perform { try await core.setBrowserConsent(name, granted: value, installed: installed) }
                    })) {
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                            Text(name).font(.rickCaption.weight(.semibold))
                            Text("Copy \(name)’s cookies and saved logins from its last-used profile.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } else { ProgressView().controlSize(.small) }
        }
        .task { installed = ChromiumBrowser.installedBrowsers() }
    }
}

extension BrowserEngine {
    var title: String {
        switch self {
        case .webKit: String(localized: "Rick's browser")
        case .chrome: String(localized: "Chrome")
        case .own: String(localized: "Your browser")
        }
    }
}

/// Rick's extension in the user's own browsers: the connection each browser needs, whether its extension is connected, and whether Rick may use it.
struct BrowserExtensionView: View {
    private static let connectionRefresh = Duration.seconds(15)
    @Bindable var core: RickCore
    @State private var browsers: [(target: ExtensionTarget, set: Bool)] = []
    @State private var connected: Set<String> = []
    @Environment(\.settingsReport) private var report
    private var installer: ExtensionInstaller { ExtensionInstaller(helper: Bundle.main.bundleURL.appending(path: "Contents/Helpers/rick")) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Own browser").font(.rickCaption.weight(.semibold))
            Text("Rick can work in your own browser, signed in as you, in a tab group named Rick. Set up the connection, load the extension from the folder below in the browser's extensions page (developer mode, Load unpacked), then allow the browser here.")
                .settingsFootnote()
            if browsers.isEmpty {
                RickEmptyState(inline: "No supported browser is installed.")
            }
            ForEach(browsers, id: \.target.key) { row in
                Toggle(isOn: Binding(get: { core.settingsFile.value.browserExtension.contains(row.target.key) }, set: { value in
                    report.perform { try await core.setBrowserExtension(row.target.key, allowed: value) }
                })) {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(row.target.name).font(.rickCaption.weight(.semibold))
                        Text(connected.contains(row.target.key) ? "Connected" : row.set ? "Connection set up, extension not connected" : "Connection not set up").settingsFootnote()
                    }
                }
            }
            HStack {
                Button("Set up connection") { report.attempt { try installer.install(); refresh() } }.disabled(browsers.isEmpty)
                Button("Remove connection") { report.attempt { try installer.uninstall(); refresh() } }.disabled(!browsers.contains { $0.set })
                Button("Show extension folder") {
                    if let folder = Bundle.main.resourceURL?.appending(path: "Extension") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                }
            }
        }
        // The extension connecting is not announced, so besides each time Rick becomes active (the person has just loaded it in the browser) a slow read covers it.
        .task { await ChangeFeed.follow([NSApplication.didBecomeActiveNotification], fallback: Self.connectionRefresh) { refresh() } }
    }

    private func refresh() {
        let installer = installer
        browsers = ExtensionTarget.installed().map { ($0, installer.isInstalled($0)) }
        connected = core.toolSystem.extensionBridge?.connected ?? []
    }
}
