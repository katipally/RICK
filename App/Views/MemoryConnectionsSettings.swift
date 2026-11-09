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
    private(set) var loaded = false
    private(set) var undoable: (entry: String, text: String)?
    var error: String?
    let store: MemoryStore?

    init(store: MemoryStore?) { self.store = store }

    func load() async {
        facts = await store?.facts() ?? []
        loaded = true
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
    @State private var model: MemoryPaneModel
    @State private var query = ""
    @Environment(\.settingsReport) private var report

    init(core: RickCore) {
        self.core = core
        _model = State(initialValue: MemoryPaneModel(store: core.toolSystem.memory))
    }

    var body: some View {
        let rows = MemoryPaneModel.visible(model.facts, matching: query)
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "What Rick remembers", actionTitle: "Open folder") { NSWorkspace.shared.open(core.home.memory) }
            Text("Each memory is a plain text file in ~/.rick/memory that you can read, edit or delete by hand. Rick saves one when you ask it to remember something. Forgetting can be undone.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            if !model.facts.isEmpty { Button("Export all as Markdown…") { export() }.font(.rickCaption) }
            if model.store == nil {
                Text("Memory is not available in this build.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            } else if !model.loaded {
                ProgressView().controlSize(.small)
            } else if model.facts.isEmpty {
                Text("Nothing remembered yet. Ask Rick to remember something, for example \"remember that I prefer short answers\".")
                    .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            } else {
                if model.facts.count > 8 { TextField("Filter memories", text: $query).rickField() }
                if rows.shown.isEmpty { Text("No memory matches.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(rows.shown) { row($0) } }
                if rows.hidden > 0 {
                    Text("\(rows.hidden.formatted()) more. Type in the filter to narrow the list.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            if let undoable = model.undoable {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text("Forgot \"\(undoable.text)\"").font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(3)
                    Spacer(minLength: 0)
                    Button("Undo") { Task { await model.undo() } }
                }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
            }
            if model.facts.count >= 300 {
                Text("Showing the newest 300. Older memories stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
        }
        .task(id: core.screenMemory.saves) { await model.load() }
        .onChange(of: model.error) { if let message = model.error { report.fail(message) } }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Rick memories.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.begin { response in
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
                Text(fact.created.formatted(date: .abbreviated, time: .shortened)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            Spacer(minLength: 0)
            Button("Forget") { Task { await model.forget(fact) } }.accessibilityLabel("Forget \(fact.text)")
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
