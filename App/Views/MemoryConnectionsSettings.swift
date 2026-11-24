import AppKit
import RChat
import RHome
import RTools
import SwiftUI
import UniformTypeIdentifiers

// MARK: Memory

@MainActor @Observable
final class MemoryPaneModel {
    /// Rows past this many are reached by the filter, so a huge folder never builds a huge list.
    static let rowLimit = 100
    private(set) var facts: [MemoryFact] = []
    private(set) var archived: [MemoryFact] = []
    private(set) var loaded = false
    private(set) var undoable: (entry: String, text: String)?
    var error: String?
    let store: MemoryStore?

    init(store: MemoryStore?) { self.store = store }

    func load() async {
        await store?.refresh()
        facts = await store?.facts() ?? []
        archived = await store?.archived() ?? []
        loaded = true
    }

    func restore(_ fact: MemoryFact) async {
        do { try await store?.restore(id: fact.id); error = nil } catch { self.error = error.localizedDescription }
        await load()
    }

    func forget(_ fact: MemoryFact) async {
        guard let store else { return }
        do {
            try await store.forget(id: fact.id)
            undoable = await store.journal().first.map { ($0.id, fact.text) }
            error = nil
        } catch { self.error = error.localizedDescription }
        await load()
    }

    func undo() async {
        guard let store, let undoable else { return }
        do { try await store.undo(undoable.entry); error = nil } catch { self.error = error.localizedDescription }
        self.undoable = nil
        await load()
    }

    /// Every fact as a Markdown list, newest first as the store lists them, with the words that led to it. O(total text).
    static func exported(_ facts: [MemoryFact]) -> String {
        func indented(_ text: String) -> String { text.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\n  ") }
        let items = facts.map { fact in
            "- " + indented(fact.text) + "\n  Saved " + fact.created.formatted(.iso8601.year().month().day()) + (fact.source.isEmpty ? "" : ". You said: " + indented(fact.source))
        }
        return "# What Rick remembers\n\n" + (items.isEmpty ? "Nothing yet.\n" : items.joined(separator: "\n") + "\n")
    }

    /// Facts whose text or quoted source contains `query`, ignoring case, newest first, at most `rowLimit`; `hidden` counts the rest. O(F).
    static func visible(_ facts: [MemoryFact], matching query: String) -> (shown: [MemoryFact], hidden: Int) {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = wanted.isEmpty ? facts : facts.filter { $0.text.localizedCaseInsensitiveContains(wanted) || $0.source.localizedCaseInsensitiveContains(wanted) }
        return (Array(matches.prefix(rowLimit)), max(matches.count - rowLimit, 0))
    }
}

struct MemorySettingsView: View {
    @Bindable var core: RickCore
    @State private var lazyModel: LazyModel<MemoryPaneModel>
    @State private var query = ""
    @Environment(\.settingsReport) private var report
    @Environment(\.notchHost) private var host

    init(core: RickCore) {
        self.core = core
        _lazyModel = State(initialValue: LazyModel { MemoryPaneModel(store: core.toolSystem.memory) })
    }
    private var model: MemoryPaneModel { lazyModel.value }

    var body: some View {
        let rows = MemoryPaneModel.visible(model.facts, matching: query)
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "What Rick remembers", actionTitle: "Open folder") { NSWorkspace.shared.open(core.home.memory) }
            Text("Each memory is a plain text file in ~/.rick/memory that you can read, edit or delete by hand. Rick saves one when you ask it to, or on its own for low-stakes facts while Learn automatically is on. Forgetting can be undone.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            if !model.facts.isEmpty { Button("Export all as Markdown…") { export() }.font(.rickCaption) }
            if model.store == nil {
                Text("Memory is not available in this build.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            } else if !model.loaded {
                ProgressView().controlSize(.small)
            } else if model.facts.isEmpty {
                Text("Nothing remembered yet. Ask Rick to remember something, for example “remember that I prefer short answers”.")
                    .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            } else {
                if model.facts.count > 8 { RickTextField("Filter memories", text: $query) }
                if rows.shown.isEmpty { Text("No memory matches.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(rows.shown) { row($0) } }
                if rows.hidden > 0 {
                    Text("\(rows.hidden.formatted()) more. Type in the filter to narrow the list.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            if !model.archived.isEmpty {
                DisclosureGroup("Archived (\(model.archived.count.formatted()))") {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(model.archived.prefix(MemoryPaneModel.rowLimit)) { archivedRow($0) } }.padding(.top, RickSpacing.sm)
                }.font(.rickCaption)
            }
            if let undoable = model.undoable {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text("Forgot “\(undoable.text)”").font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(3)
                    Spacer(minLength: 0)
                    Button("Undo") { Task { await model.undo() } }
                }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
            }
            if model.facts.count >= 300 {
                Text("Showing the newest 300. Older memories stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
        }
        .task(id: core.memoryChanges) { await model.load() }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Rick memories.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.present(holding: host) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try MemoryPaneModel.exported(model.facts).write(to: url, atomically: true, encoding: .utf8); model.error = nil }
            catch { model.error = String(localized: "Could not save the export: \(error.localizedDescription)") }
        }
    }

    private func row(_ fact: MemoryFact) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(fact.text).font(.rickRow).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if !fact.source.isEmpty {
                    Text("You said: “\(fact.source)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Text([fact.kindLine, fact.created.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: ". ")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            Spacer(minLength: 0)
            Button("Forget") { Task { await model.forget(fact) } }.accessibilityLabel("Forget \(fact.text)")
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    private func archivedRow(_ fact: MemoryFact) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(fact.text).font(.rickRow).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let archive = fact.archive {
                    Text("\(archive.reason.label), \(archive.date.formatted(date: .abbreviated, time: .omitted))").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            Spacer(minLength: 0)
            Button("Restore") { Task { await model.restore(fact) } }.accessibilityLabel("Restore \(fact.text)")
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

// MARK: Browser consent

/// One switch per installed browser: only a browser switched on here has its sign-ins copied for Rick's own browser window.
struct BrowserConsentView: View {
    @Bindable var core: RickCore
    @State private var installed: [String]?
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let installed {
                if installed.isEmpty {
                    Text("No supported browser is installed, so there are no sign-ins to copy. Rick can download one for its own use.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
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
                Text("No supported browser is installed.").settingsFootnote()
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
