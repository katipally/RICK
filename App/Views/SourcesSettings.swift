import AppKit
import RHome
import RSources
import SwiftUI

/// Settings > Privacy: the sources Rick learns from, each off until chosen, and what a model off this Mac may read of them.
struct SourcesSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var statuses: [PersonalSource: SourceStatus] = [:]
    @State private var confirmingDelete = false

    var body: some View {
        let settings = core.settingsFile.value.sources
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection("Sources Rick learns from") {
                Text("Everything stays on this Mac, in a local index. Rick blanks keys, passwords and card numbers before it stores any text.").settingsFootnote()
                ForEach(PersonalSource.allCases) { source in
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        SettingsToggle(source.title, footnote: source.footnote, isOn: Binding(get: { settings.isOn(source) }, set: { value in report.attempt { try core.setSource(source, on: value) } }))
                        if settings.isOn(source), let status = statuses[source] { statusRow(source, status) }
                    }
                }
                SettingsToggle("People and places",
                               footnote: "Rick links the people, places and topics it sees in the sources above, your calendar and meetings, so it can answer questions about them. Off: nothing is linked.",
                               isOn: Binding(get: { settings.graph }, set: { value in report.attempt { try core.setSources { $0.graph = value } } }))
                SettingsToggle("Suggest routines from my habits",
                               footnote: "When you open the same app or site at about the same time on several weekdays, Rick offers to make it a routine. It reads your browser history, and each offer asks first.",
                               isOn: Binding(get: { settings.habits }, set: { value in report.attempt { try core.setSources { $0.habits = value } } }))
                SettingsToggle("Learn my writing style from sent messages",
                               footnote: "Rick reads your sent texts and the subjects of your sent mail, on this Mac, and keeps one short note on how you write: tone, length, greetings and sign-offs. Drafts use it. Needs Messages or Mail on above. A model off this Mac reads them only where Cloud models allows it.",
                               isOn: Binding(get: { settings.writingStyle }, set: { value in report.attempt { try core.setSources { $0.writingStyle = value } } }))
                    .disabled(!(settings.isOn(.messages) || settings.isOn(.mail)))
                if settings.writingStyle {
                    SettingsRow("Your writing style", footnote: "It is one note in Memory. Edit it there, or delete it and Rick learns again from your latest messages.") {
                        Button("Open Memory") { Task { await DeepLink.memory(fact: nil).show() } }
                    }
                }
                SettingsRow("Keep source data for", footnote: "Older rows, and people and places not seen since, are deleted.") {
                    SettingsMenu(selection: Binding(get: { settings.retentionDays }, set: { value in report.attempt { try core.setSources { $0.retentionDays = value } } }),
                                 options: [30, 90, 180, 365], title: DataSettingsView.days)
                }
                SettingsRow("Delete what these sources collected", footnote: "Clears every index and the people, places and habits learned from them. Sources that are on start again from the last retention period.") {
                    Button("Delete…", role: .destructive) { confirmingDelete = true }
                }
            }
            cloud(settings)
        }
        // A source's state changes with its own passes and switches (announced), and with a permission granted in System Settings, which Rick learns of when it is next active.
        .task { await ChangeFeed.follow([SourcesService.statusChanged, NSApplication.didBecomeActiveNotification]) { await refresh() } }
        .heldConfirmationDialog("Delete everything these sources collected?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { report.perform { try await core.sources?.wipeAll() } }
        } message: {
            Text("Rick keeps no copy. Messages, Mail, Safari and the rest are not touched.")
        }
    }

    private func refresh() async {
        let service = core.sources
        statuses = await Task.detached { Dictionary(uniqueKeysWithValues: PersonalSource.allCases.compactMap { source in service.map { (source, $0.status(source)) } }) }.value
    }

    @ViewBuilder private func statusRow(_ source: PersonalSource, _ status: SourceStatus) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(spacing: RickSpacing.md) {
                switch status {
                case .off: EmptyView()
                case .needsPermission(let permission):
                    StatusLabel(text: permission.needs, tone: .warning)
                    Spacer(minLength: 0)
                    switch permission {
                    case .fullDisk:
                        Button("Open System Settings") { NSWorkspace.shared.open(permission.pane) }
                    case .location:
                        Button("Allow") { Task { await core.sources?.requestPermission(.location) } }
                        Button("Open System Settings") { NSWorkspace.shared.open(permission.pane) }
                    case .health: Button("Allow") { Task { await core.sources?.requestPermission(.health) } }
                    }
                case .indexing: StatusLabel(text: "Reading new items", symbol: "arrow.triangle.2.circlepath")
                case .ready(let date):
                    if let date { StatusLabel(text: "Up to date, read \(date.formatted(.relative(presentation: .named)))", tone: .success) } else { StatusLabel(text: "Ready", tone: .success) }
                case .unavailable(let reason): StatusLabel(text: "\(reason)", tone: .warning)
                }
            }
            if case .needsPermission(.fullDisk) = status { Text("Relaunch Rick after granting Full Disk Access.").settingsFootnote() }
        }
    }

    @ViewBuilder private func cloud(_ settings: SourcesSettings) -> some View {
        let on = PersonalSource.allCases.filter(settings.isOn)
        SettingsSection("Cloud models") {
            Text("When a chat could be answered by Apple's Private Cloud Compute or a cloud provider, this is what that model may read. Ask each time shows you a question before every read. Never keeps the source on this Mac.")
                .settingsFootnote()
            if on.isEmpty { Text("Turn on a source above to set this for it.").settingsFootnote() }
            ForEach(on) { source in
                SettingsRow(source.title) {
                    SettingsMenu(selection: Binding(get: { settings.access(source.origin) }, set: { value in report.attempt { try core.setSources { $0.cloud[source.rawValue] = value } } }),
                                 options: CloudAccess.allCases, title: Self.title)
                }
            }
        }
    }

    private static func title(_ access: CloudAccess) -> String {
        switch access {
        case .ask: String(localized: "Ask each time")
        case .allowed: String(localized: "Allowed")
        case .never: String(localized: "Never")
        }
    }
}

private extension PersonalSource {
    var title: LocalizedStringKey {
        switch self {
        case .browser: "Browser history"
        case .messages: "Messages"
        case .mail: "Mail"
        case .location: "Places I stay at"
        case .health: "Health summaries"
        }
    }

    var footnote: LocalizedStringKey {
        switch self {
        case .browser: "Pages you visited in Safari and Chromium browsers, without the part of an address after the question mark. Safari needs Full Disk Access."
        case .messages: "Who you wrote to and what was said, read from the Messages app. Needs Full Disk Access."
        case .mail: "Sender, subject, date and mailbox of your mail, never the message itself. Needs Full Disk Access."
        case .location: "Where you stayed and for how long, as macOS notices it. No route is kept, and places are never looked up online."
        case .health: "Daily steps, time asleep and workouts from Apple Health."
        }
    }
}

private extension SourcePermission {
    var needs: LocalizedStringKey {
        switch self {
        case .fullDisk: "Needs Full Disk Access"
        case .location: "Needs Location access"
        case .health: "Needs Health access"
        }
    }

    var pane: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?" + (self == .location ? "Privacy_LocationServices" : "Privacy_AllFiles"))!
    }
}
