import RBrowser
import RDesign
import RHome
import RStore
import SafariServices
import SwiftUI
import UniformTypeIdentifiers

/// Bookmarks, history, sign-ins and saved passwords from Safari, plus what the Mac imported and synced here. Passwords live only in the Keychain; Rick fills a sign-in form itself after asking.
struct BrowserDataSection: View {
    @State private var model: BrowserDataModel?
    @State private var choosing = false
    @State private var confirmingRemove = false
    @State private var exportProblem: String?

    var body: some View {
        Section {
            if let model {
                rows(model)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
        } header: {
            RickSectionHeader(title: "Browser data").textCase(nil).task { await load() }
        } footer: {
            Text("Safari's export holds your saved passwords as plain text. Rick reads it once, keeps passwords in your Keychain only, and deletes the file afterwards.")
        }
        .listRowBackground(Color.rickSurface)
    }

    /// Runs with the header, which is on screen once per visit, so the watch ends when the section leaves.
    private func load() async {
        if model == nil, let graph = try? await AppEnvironment.shared.resolve() {
            model = BrowserDataModel(store: BrowserDataStore(database: graph.database), cookieBackup: WebKitOptions.cookieBackup(in: RickHome.resolved()))
        }
        await model?.watch()
    }

    @ViewBuilder private func rows(_ model: BrowserDataModel) -> some View {
        Button {
            SFSafariSettings.openExportBrowsingDataSettings { error in
                guard let message = error?.localizedDescription else { return }
                Task { @MainActor in exportProblem = message }
            }
        } label: {
            Text("Export from Safari").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.secondary))
        Button { choosing = true } label: {
            Text("Import Safari export").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.secondary))
        .disabled(model.working != nil)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.zip]) { result in
            if case .success(let url) = result { Task { await model.importSafariExport(url) } }
        }
        if let working = model.working { HStack(spacing: RickSpacing.sm) { ProgressView(); Text("\(working)…") }.font(.rickFootnote) }
        if let problem = model.problem ?? exportProblem { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.error.symbol) }.font(.rickFootnote).foregroundStyle(Color.rickError) }
        if let summary = model.summary {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Label("Imported \(summary.bookmarks) bookmarks, \(summary.history) history entries and \(summary.credentials) logins.", systemImage: RickTone.success.symbol).foregroundStyle(Color.rickSuccess)
                ForEach(summary.notes, id: \.self) { Text(verbatim: $0).foregroundStyle(Color.rickTextSecondary) }
            }
            .font(.rickFootnote)
        }
        let counts = model.counts
        if !counts.isEmpty || model.logins > 0 {
            LabeledContent("Bookmarks") { Text(counts.bookmarks.formatted()) }
            LabeledContent("History") { Text(counts.history.formatted()) }
            LabeledContent("Signed in on") { Text("\(counts.cookieDomains) sites") }
            LabeledContent("Saved logins") { Text(model.logins.formatted()) }
            Button(role: .destructive) { confirmingRemove = true } label: {
                Text("Remove imported data").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.destructive))
            .disabled(model.working != nil)
            .confirmationDialog("Remove all imported browser data?", isPresented: $confirmingRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { Task { await model.removeAll() } }
                Button("Keep it", role: .cancel) {}
            } message: {
                Text("Deletes the bookmarks, history, cookies and saved logins on this iPhone and, through iCloud, on your Mac.")
            }
        }
    }
}
