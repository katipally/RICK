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
                if model.facts.count > 8 { TextField("Filter memories", text: $query).textFieldStyle(.roundedBorder) }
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
            if let error = model.error { Text(error).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
            if model.facts.count >= 300 {
                Text("Showing the newest 300. Older memories stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            Divider().padding(.vertical, RickSpacing.sm)
            RoutinesSettingsView(core: core)
        }
        .task { await model.load() }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Rick memories.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try MemoryPaneModel.exported(model.facts).write(to: url, atomically: true, encoding: .utf8); model.error = nil }
            catch { model.error = "Could not save the export: " + error.localizedDescription }
        }
    }

    private func row(_ fact: MemoryFact) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(fact.text).font(.rickRow).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if !fact.source.isEmpty {
                    Text("You said: \"\(fact.source)\"").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Text(fact.created.formatted(date: .abbreviated, time: .shortened)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            Spacer(minLength: 0)
            Button("Forget") { Task { await model.forget(fact) } }
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

// MARK: Connections

@MainActor @Observable
final class ConnectionsModel {
    static let appLimit = 50
    private(set) var snapshot: ProbeSnapshot?
    private(set) var scanning = false
    /// Tools, skills and servers that are known not to work now, with the reason. Empty before the first scan finishes.
    private(set) var blocked: [Capability] = []
    private(set) var apps: [InstalledApp] = []

    func scan(_ core: RickCore) async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let next = await core.probes.refresh()
        var states: [String: MCPDependencyStatus] = [:]
        for server in core.mcpServers { states[server.name] = await core.mcp.status(of: server.name) }
        let tools = RickTools.make(core.toolSystem, approver: core.approver, trace: ToolTrace())
        blocked = CapabilityCatalog(tools: tools, skills: core.enabledSkills, servers: states, snapshot: next).entries
            .filter { !$0.status.isReady && [.tool, .skill, .mcp].contains($0.kind) }
        apps = next.apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        snapshot = next
    }

    /// Apps whose name or bundle id contains `query`, ignoring case, at most `appLimit`; `hidden` counts the rest. O(A).
    static func visible(_ apps: [InstalledApp], matching query: String) -> (shown: [InstalledApp], hidden: Int) {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = wanted.isEmpty ? apps : apps.filter { $0.name.localizedCaseInsensitiveContains(wanted) || $0.bundleID.localizedCaseInsensitiveContains(wanted) }
        return (Array(matches.prefix(Self.appLimit)), max(matches.count - Self.appLimit, 0))
    }
}

extension ProbeFinding.State {
    var symbol: String {
        switch self { case .ok: "checkmark.circle.fill"; case .needsSetup: "exclamationmark.triangle.fill"; case .absent: "minus.circle"; case .unknown: "questionmark.circle" }
    }
    var tint: Color {
        switch self { case .ok: .rickSuccess; case .needsSetup: .rickWarning; case .absent, .unknown: .rickTextTertiary }
    }
    func label(in group: ProbeFinding.Group) -> String {
        switch self {
        case .ok: group == .access ? "Allowed" : group == .commands ? "Installed" : "Scanned"
        case .needsSetup: "Needs setup"
        case .absent: "Not installed"
        case .unknown: "Unknown"
        }
    }
}

struct ConnectionsSettingsView: View {
    @Bindable var core: RickCore
    @State private var model = ConnectionsModel()
    @State private var query = ""

    var body: some View {
        let findings = ProbeSnapshot.findings(model.snapshot)
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "Apps Rick found", actionTitle: model.scanning ? "Scanning…" : "Rescan") { Task { await model.scan(core) } }
            Text("Rick looks at what is installed and which access you have given it, and never asks for anything while it looks. A check that has not finished says unknown.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            if let snapshot = model.snapshot, !snapshot.unfinished.isEmpty {
                Text("Some checks did not finish in time (\(snapshot.unfinished.sorted().joined(separator: ", "))). Rescan to try again.")
                    .font(.rickCaption).foregroundStyle(Color.rickWarning).fixedSize(horizontal: false, vertical: true)
            }
            group("Access", findings.filter { $0.group == .access })
            apps(findings.first { $0.group == .apps })
            group("Command line tools", findings.filter { $0.group == .commands })
            blocked
        }
        .task { await model.scan(core) }
    }

    private func group(_ title: String, _ findings: [ProbeFinding]) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: title)
            ForEach(findings) { finding in
                row(finding.name, state: finding.state, group: finding.group, detail: finding.detail, pane: finding.group == .access ? Self.pane(for: finding.name) : nil)
            }
        }
    }

    private func apps(_ finding: ProbeFinding?) -> some View {
        let rows = ConnectionsModel.visible(model.apps, matching: query)
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Installed apps")
            if let finding { row(finding.name, state: finding.state, group: .apps, detail: finding.detail, pane: nil) }
            if model.apps.count > 8 { TextField("Filter apps", text: $query).textFieldStyle(.roundedBorder) }
            LazyVStack(alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(rows.shown, id: \.path) { app in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(app.name).font(.rickCaption.weight(.semibold))
                        Text(app.bundleID.isEmpty ? app.path : app.bundleID).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).textSelection(.enabled)
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
            if rows.hidden > 0 { Text("\(rows.hidden.formatted()) more. Type in the filter to narrow the list.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
        }
    }

    @ViewBuilder private var blocked: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Not working right now")
            if model.snapshot == nil {
                Text("Unknown until the first check finishes.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            } else if model.blocked.isEmpty {
                Text("Nothing is known to be blocked.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            }
            ForEach(model.blocked) { capability in
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text("\(capability.name) · \(capability.kind.rawValue)").font(.rickRow)
                    Text(capability.status.reason ?? "Unavailable.").font(.rickFootnote).foregroundStyle(Color.rickWarning).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
            }
        }
    }

    private func row(_ title: String, state: ProbeFinding.State, group: ProbeFinding.Group, detail: String, pane: URL?) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            Image(systemName: state.symbol).foregroundStyle(state.tint)
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(title).font(.rickRow)
                Text(state.label(in: group)).font(.rickCaption).foregroundStyle(state.tint)
                Text(detail).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if state == .needsSetup, let pane { Button("Open Settings") { NSWorkspace.shared.open(pane) } }
        }.rickCard()
    }

    private static func pane(for name: String) -> URL? {
        let privacy = ["Calendar": "Calendars", "Reminders": "Reminders", "Contacts": "Contacts", "Accessibility": "Accessibility", "Screen recording": "ScreenCapture"]
        return privacy[name].flatMap { URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\($0)") }
    }
}

// MARK: Browser consent

/// One switch per installed browser: only a browser switched on here has its sign-ins copied for Rick's own browser window.
struct BrowserConsentView: View {
    @Bindable var core: RickCore
    @State private var installed: [String]?
    @State private var error: String?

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
                        Task {
                            do { try await core.setBrowserConsent(name, granted: value, installed: installed); error = nil } catch { self.error = error.localizedDescription }
                        }
                    })) {
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                            Text(name).font(.rickCaption.weight(.semibold))
                            Text("Copy \(name)'s cookies and saved logins from its last-used profile.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } else { ProgressView().controlSize(.small) }
            if let error { Text(error).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
        }
        .task { installed = ChromiumBrowser.installedBrowsers() }
    }
}
