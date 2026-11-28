import AppKit
import RBrowser
import RDesign
import RStore
import SwiftUI
import UniformTypeIdentifiers

/// Bookmarks, history, sign-ins and saved passwords brought in from another browser. Passwords go to the Keychain and nowhere else; the rest syncs to the iPhone when sync is on.
struct BrowserDataSettingsView: View {
    @Bindable var core: RickCore
    @State private var model: BrowserDataModel?
    @State private var importing: ChromiumFamily?
    @State private var confirmingRemove = false
    @Environment(\.notchHost) private var host

    var body: some View {
        SettingsSection("Browser data") {
            if let model {
                content(model)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task {
            let model = BrowserDataModel(store: BrowserDataStore(database: core.database), cookieBackup: WebKitOptions.cookieBackup(in: core.home))
            self.model = model
            await model.watch()
        }
        .heldConfirmationDialog("Import from \(importing?.name ?? "browser")?", isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) {
            Button("Import") { if let family = importing, let model { Task { await model.importChromium(family) } } }
        } message: { Text("Bookmarks, history, cookies and saved passwords. macOS will ask for your login password to unlock the browser's key. Decline it and only bookmarks and history come in.") }
        .heldConfirmationDialog("Remove all imported browser data?", isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) { if let model { Task { await model.removeAll() } } }
        } message: { Text("Deletes the imported bookmarks, history, cookies and every saved login Rick holds, on this Mac and, through iCloud, on your iPhone.") }
    }

    @ViewBuilder private func content(_ model: BrowserDataModel) -> some View {
        Text("Import what a browser knows so Rick starts signed in. Rick reads it once, keeps bookmarks and history, signs the web view in with your cookies, and puts saved passwords in your Keychain. It never shows a password to the model: Rick fills a sign-in form itself, and asks you first.")
            .settingsFootnote()
        ForEach(model.chromiumBrowsers) { family in
            SettingsRow(LocalizedStringKey(family.name), footnote: "Uses the profile you used last. macOS asks you to allow Rick to read \(family.name)'s saved key.") {
                Button("Import…") { importing = family }
                    .buttonStyle(.rick(.secondary, size: .compact))
                    .disabled(model.working != nil)
                    .accessibilityLabel("Import from \(family.name)")
            }
        }
        SettingsRow("Safari export", footnote: "In Safari choose File, Export, Browsing Data to File, then pick the ZIP here. It brings bookmarks, history and saved passwords. Rick deletes the ZIP after importing.") {
            HStack(spacing: RickSpacing.sm) {
                Button("Open Safari") {
                    if let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") { NSWorkspace.shared.openApplication(at: safari, configuration: NSWorkspace.OpenConfiguration()) }
                }
                    .buttonStyle(.rick(.secondary, size: .compact))
                Button("Choose ZIP…") { chooseExport(model) }
                    .buttonStyle(.rick(.secondary, size: .compact))
                    .disabled(model.working != nil)
            }
        }
        SettingsRow("Safari on this Mac", footnote: "Reads bookmarks and history directly. This needs Full Disk Access; without it, use the export above.") {
            Button("Import") { Task { await model.importSafariOnThisMac() } }
                .buttonStyle(.rick(.secondary, size: .compact))
                .disabled(model.working != nil)
        }
        status(model)
        imported(model)
    }

    @ViewBuilder private func status(_ model: BrowserDataModel) -> some View {
        if let working = model.working {
            HStack(spacing: RickSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("\(working)…").settingsFootnote()
            }
            .accessibilityElement(children: .combine)
        }
        if let problem = model.problem {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                StatusLabel(text: LocalizedStringKey(problem), tone: .error)
                if model.needsFullDiskAccess {
                    Button("Open Full Disk Access") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
                        .buttonStyle(.rick(.secondary, size: .compact))
                }
            }
        }
        if let summary = model.summary {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                StatusLabel(text: "Imported \(summary.bookmarks) bookmarks, \(summary.history) history entries, \(summary.cookies) cookies and \(summary.credentials) logins.", tone: .success)
                ForEach(summary.notes, id: \.self) { StatusLabel(text: LocalizedStringKey($0), tone: .warning) }
                if summary.skippedCredentials > 0 {
                    Text("\(summary.skippedCredentials) logins were left out because they are not for an https site or have no password.").settingsFootnote()
                }
            }
        }
    }

    @ViewBuilder private func imported(_ model: BrowserDataModel) -> some View {
        let counts = model.counts
        if !counts.isEmpty || model.logins > 0 {
            SettingsRow("Imported", footnote: "\(counts.bookmarks) bookmarks, \(counts.history) history entries, \(counts.cookies) cookies on \(counts.cookieDomains) sites, \(model.logins) saved logins.") {
                Button("Remove…", role: .destructive) { confirmingRemove = true }
                    .buttonStyle(.rick(.destructive, size: .compact))
                    .disabled(model.working != nil)
                    .accessibilityLabel("Remove imported browser data")
            }
        }
    }

    private func chooseExport(_ model: BrowserDataModel) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        panel.message = String(localized: "Choose the ZIP Safari exported.")
        panel.present(holding: host) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.importSafariExport(url) }
        }
    }
}
