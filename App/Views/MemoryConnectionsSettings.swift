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
    private(set) var lessonCount = 0
    private(set) var hasProfile = false
    private(set) var undoable: (entry: String, text: String)?
    var error: String?
    /// True for the first load after the pane appears, which rescans the folders so edits made by hand show; a store's own saves keep its index current.
    var rescan = true
    let store: MemoryStore?
    let lessons: MemoryStore?

    init(store: MemoryStore?, lessons: MemoryStore? = nil) { self.store = store; self.lessons = lessons }

    /// Nothing to export or forget.
    var isEmpty: Bool { facts.isEmpty && archived.isEmpty && lessonCount == 0 && !hasProfile }

    func load() async {
        if rescan {
            rescan = false
            await store?.refresh()
            await lessons?.refresh()
        }
        facts = await store?.facts() ?? []
        archived = await store?.archived() ?? []
        lessonCount = await lessons?.facts().count ?? 0
        hasProfile = await !(store?.profileLines().isEmpty ?? true)
        loaded = true
    }

    /// Saved as written by the person, so no background pass changes it afterwards (`isProtected`).
    func revise(_ fact: MemoryFact, to text: String) async {
        do { _ = try await store?.revise(id: fact.id, text: text, writer: MemoryWriter(path: .settings)); error = nil } catch { self.error = error.localizedDescription }
        await load()
    }

    /// Erases both stores. No undo: the journal goes with them.
    func forgetAll() async {
        do {
            _ = try await store?.forgetAll()
            _ = try await lessons?.forgetAll()
            error = nil
        } catch { self.error = error.localizedDescription }
        undoable = nil
        await load()
    }

    /// The export reads every archived file, not just the ones the list shows, and the profile lines that Forget all also deletes.
    func exportText() async -> String {
        Self.exported(await store?.facts() ?? [], lessons: await lessons?.facts() ?? [], archived: await store?.archived(limit: .max) ?? [], profile: await store?.profileLines() ?? [])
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

    /// "## Profile" first when it holds any lines (the facts then go under "## Memories"), then every fact as a Markdown list, newest first as the store lists them, with the words that led to it, then "## Lessons" and "## Archived" when they hold any. O(total text).
    static func exported(_ facts: [MemoryFact], lessons: [MemoryFact] = [], archived: [MemoryFact] = [], profile: [String] = []) -> String {
        func indented(_ text: String) -> String { text.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\n  ") }
        func day(_ date: Date) -> String { date.formatted(.iso8601.year().month().day()) }
        func item(_ fact: MemoryFact) -> String {
            var line = "- " + indented(fact.text) + "\n  Saved " + day(fact.created)
            if !fact.source.isEmpty { line += ". You said: " + indented(fact.source) }
            if let did = fact.did { line += "\n  After Rick: " + indented(did) }
            if let archive = fact.archive { line += "\n  Archived " + day(archive.date) + ": " + archive.reason.label }
            return line
        }
        func block(_ title: String?, _ facts: [MemoryFact]) -> String? {
            facts.isEmpty ? nil : (title.map { "## \($0)\n\n" } ?? "") + facts.map(item).joined(separator: "\n") + "\n"
        }
        let about = profile.isEmpty ? nil : "## Profile\n\n" + profile.map { "- " + $0 + "\n" }.joined()
        let blocks = [about, block(about == nil ? nil : "Memories", facts), block("Lessons", lessons), block("Archived", archived)].compactMap { $0 }
        return "# What Rick remembers\n\n" + (blocks.isEmpty ? "Nothing yet.\n" : blocks.joined(separator: "\n"))
    }

    /// Who wrote the fact and how, such as "You asked in chat (iPhone)", plus "said 3 times" when confirmed more than once.
    static func provenanceLine(_ fact: MemoryFact) -> String {
        let place = fact.writer?.surface.flatMap { ["phone": "iPhone", "voice": String(localized: "voice")][$0] }
        let how: String = if fact.handEdited || fact.writer?.path == .settings { String(localized: "Edited by you") }
            else if let writer = fact.writer {
                switch writer.path {
                case .tool: place.map { String(localized: "You asked in chat (\($0))") } ?? String(localized: "You asked in chat")
                case .reflect: String(localized: "Learned from chat")
                case .retrospective: String(localized: "Learned after a task")
                case .style: String(localized: "Learned from how you write")
                case .settings: String(localized: "Edited by you")
                }
            }
            else if fact.origin.isEmpty { String(localized: "Written by hand") }
            else { String(localized: "Saved from chat") }
        return fact.confirmations > 1 ? how + ", " + String(localized: "said \(fact.confirmations) times") : how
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
    /// The fact being edited and its draft; one at a time.
    @State private var editing: (id: String, text: String)?
    @State private var confirmingForgetAll = false
    @Environment(\.settingsReport) private var report
    @Environment(\.notchHost) private var host

    init(core: RickCore) {
        self.core = core
        _lazyModel = State(initialValue: LazyModel { MemoryPaneModel(store: core.toolSystem.memory, lessons: core.lessons) })
    }
    private var model: MemoryPaneModel { lazyModel.value }

    var body: some View {
        let rows = MemoryPaneModel.visible(model.facts, matching: query)
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "What Rick remembers", actionTitle: "Open folder") { NSWorkspace.shared.open(core.home.memory) }
            Text("Each memory is a plain text file in ~/.rick/memory that you can read, edit or delete by hand. Rick saves one when you ask it to, or on its own for low-stakes facts while Learn automatically is on. Forgetting can be undone. Edit a memory here and Rick will not change it on its own.")
                .settingsFootnote(.rickTextSecondary)
            if !model.isEmpty {
                HStack(spacing: RickSpacing.md) {
                    Button("Export all as Markdown…") { export() }
                        .help("Saves your profile, memories, lessons and archive as one Markdown file")
                    Button("Forget all memories…", role: .destructive) { confirmingForgetAll = true }
                        .help("Deletes your profile, every memory and lesson, and the archive")
                }.font(.rickCaption)
            }
            if model.store == nil {
                StatusLabel(text: "Memory is not available in this build.", tone: .warning)
            } else if !model.loaded {
                ProgressView().controlSize(.small)
            } else if model.facts.isEmpty {
                RickEmptyState(inline: "Nothing remembered yet. Ask Rick to remember something, for example “remember that I prefer short answers”.")
            } else {
                if model.facts.count > 8 { RickTextField("Filter memories", text: $query) }
                if rows.shown.isEmpty { RickEmptyState(inline: "No memory matches.") }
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
            if model.facts.count >= MemoryStore.scanLimit {
                Text("Showing the newest \(MemoryStore.scanLimit.formatted()). Older memories stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
        }
        .task(id: core.memoryChanges) { await model.load() }
        .onDisappear { model.rescan = true }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
        .holdsNotchOpen(editing != nil)
        .heldConfirmationDialog("Forget everything Rick remembers?", isPresented: $confirmingForgetAll) {
            Button("Forget all", role: .destructive) {
                editing = nil
                core.memoryPass?.clear()
                Task {
                    await model.forgetAll()
                    core.memoryChanges += 1
                }
            }
        } message: { Text("This deletes every fact, your profile lines, lessons, the archive and the undo history. It cannot be undone.") }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Rick memories.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.present(holding: host) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await model.exportText().write(to: url, atomically: true, encoding: .utf8); model.error = nil }
                catch { model.error = String(localized: "Could not save the export: \(error.localizedDescription)") }
            }
        }
    }

    private func save(_ fact: MemoryFact) {
        guard let text = editing?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editing = nil
        Task { await model.revise(fact, to: text) }
    }

    private func row(_ fact: MemoryFact) -> some View {
        let isEditing = editing?.id == fact.id
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.md) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    if isEditing {
                        RickTextField("Edit this memory", text: Binding(get: { editing?.text ?? "" }, set: { editing?.text = $0 }), prompt: "Memory", lines: 1...6,
                                      writingTools: true, focusOnAppear: true) { save(fact) }
                    } else {
                        Text(fact.text).font(.rickRow).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    if !fact.source.isEmpty {
                        Text("You said: “\(fact.source)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Text([fact.kindLine, MemoryPaneModel.provenanceLine(fact), fact.created.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: ". "))
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if !isEditing {
                    Button("Edit") { editing = (fact.id, fact.text) }.accessibilityLabel("Edit \(fact.text)")
                    Button("Forget") { Task { await model.forget(fact) } }.accessibilityLabel("Forget \(fact.text)")
                }
            }
            if isEditing {
                HStack(spacing: RickSpacing.sm) {
                    Spacer(minLength: 0)
                    Button("Cancel") { editing = nil }.buttonStyle(.rick(.ghost, size: .compact)).keyboardShortcut(.cancelAction)
                    Button("Save") { save(fact) }.buttonStyle(.rick(.secondary, size: .compact))
                        .disabled(editing?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                        .accessibilityHint("Rick will not change this memory on its own after you edit it")
                }
            }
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
