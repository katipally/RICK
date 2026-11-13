import AppKit
import RHome
import RStore
import SwiftUI

/// What Rick keeps on this Mac, how long the logs and undo copies stay, and the one button that deletes it all.
struct DataSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @Environment(\.rickContentHidden) private var hidden
    @State private var usage: StorageUsage?
    @State private var pass = 0
    @State private var confirming = false
    @State private var legacyBytes: Int64?
    @State private var confirmingLegacy = false

    private struct Measure: Hashable { let hidden: Bool; let pass: Int }

    var body: some View {
        SettingsSection("Data and storage", actionTitle: "Refresh", action: { usage = nil; pass += 1 }) {
            storage
            SettingsRow("Keep the activity log for", footnote: "Every approval and action is logged. Older entries are dropped. The log is also capped at \(AuditRetention().keepRows.formatted()) entries.") {
                SettingsMenu(selection: Binding(get: { core.settingsFile.value.auditRetentionDays }, set: { value in report.perform { try await core.setAuditRetentionDays(value) } }),
                             options: [30, 90, 180, 365], title: Self.days)
            }
            SettingsRow("Keep undo copies for", footnote: "Older changes can no longer be undone, and the file copies kept for them are deleted.") {
                SettingsMenu(selection: Binding(get: { core.settingsFile.value.undoRetentionDays }, set: { value in report.perform { try await core.setUndoRetentionDays(value) } }),
                             options: [7, 30, 90, 365], title: Self.days)
            }
            if let legacyBytes {
                SettingsRow("Old Time Travel data", footnote: "Screens and search data from Time Travel, which Rick no longer uses. \(Self.size(legacyBytes)) on this Mac.") {
                    Button("Delete…", role: .destructive) { confirmingLegacy = true }
                        .buttonStyle(.rick(.destructive, size: .compact))
                        .accessibilityLabel("Delete old Time Travel data")
                }
            }
            SettingsRow("Delete all data", footnote: "Erases your chats, memory, tasks, logs, attachments, browser copies, undo copies and settings, then restarts Rick.") {
                Button("Delete…", role: .destructive) { confirming = true }
                    .buttonStyle(.rick(.destructive, size: .compact))
                    .accessibilityLabel("Delete all Rick data")
            }
        }
        .task(id: Measure(hidden: hidden, pass: pass)) {
            guard !hidden else { return }
            let home = core.home
            let work = Task.detached(priority: .utility) { StorageUsage.measure(home) }
            let measured = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { usage = measured }
            let oldWork = Task.detached(priority: .utility) { LegacyTimelineData.isPresent(in: home) ? LegacyTimelineData.byteCount(in: home) : nil }
            let old = await withTaskCancellationHandler { await oldWork.value } onCancel: { oldWork.cancel() }
            if !Task.isCancelled { legacyBytes = old }
        }
        .holdsNotchOpen(confirming || confirmingLegacy)
        .confirmationDialog("Delete old Time Travel data?", isPresented: $confirmingLegacy) {
            Button("Delete", role: .destructive) {
                let home = core.home
                report.perform {
                    try await Task.detached(priority: .utility) { try LegacyTimelineData.remove(in: home) }.value
                    legacyBytes = nil
                    LegacyTimelineOffer.settle(center: core.proactive)
                    pass += 1
                }
            }
        } message: { Text("This permanently deletes the saved screens and search data. Nothing else changes.") }
        .sheet(isPresented: $confirming) { EraseAllDataSheet(core: core) }
    }

    @ViewBuilder private var storage: some View {
        if let usage {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(StorageUsage.Category.allCases) { category in
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.md) {
                        Text(Self.name(category)).font(.rickBody).frame(maxWidth: .infinity, alignment: .leading)
                        Text(Self.size(usage[category])).font(.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.md) {
                    Text("Total").font(.rickRow).frame(maxWidth: .infinity, alignment: .leading)
                    Text(Self.size(usage.total)).font(.rickCaption.weight(.semibold)).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
        } else {
            HStack(spacing: RickSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Measuring…").settingsFootnote()
            }
            .accessibilityElement(children: .combine)
        }
    }

    private static func name(_ category: StorageUsage.Category) -> String {
        switch category {
        case .database: String(localized: "Chats and tasks")
        case .attachments: String(localized: "Attachments")
        case .logs: String(localized: "Logs")
        case .browser: String(localized: "Browser copies")
        case .undo: String(localized: "Undo copies")
        case .meetings: String(localized: "Meetings")
        case .other: String(localized: "Memory, skills, models and settings")
        }
    }

    private static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
    static func days(_ count: Int) -> String { count == 365 ? String(localized: "1 year") : String(localized: "\(count) days") }
}

/// A confirmation that says what goes, offers the Keychain, and does not start until asked.
private struct EraseAllDataSheet: View {
    @Bindable var core: RickCore
    @Environment(\.dismiss) private var dismiss
    @State private var alsoKeys = false
    @State private var erasing = false
    @State private var refusal: String?
    @State private var finished: [String]?

    private var folder: String { (core.home.root.path as NSString).abbreviatingWithTildeInPath }

    private static var erased: [String] {
        [String(localized: "Chats and History"), String(localized: "Memory"), String(localized: "Tasks, routines and the activity log"), String(localized: "Logs"),
         String(localized: "Saved attachments"), String(localized: "Copies of browser logins"), String(localized: "Undo copies"),
         String(localized: "Settings, connections, imported skills and downloaded voices")]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                Text("Delete all Rick data?").font(.rickTitle).accessibilityAddTraits(.isHeader)
                if let finished { result(finished) } else { confirmation }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.lg)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minWidth: RickSize.sheetMin, idealWidth: RickSize.sheetIdeal, maxWidth: RickSize.sheetMax)
        .background(Color.rickSolid)
        .toggleStyle(RickToggleStyle())
        .interactiveDismissDisabled(erasing || finished != nil)
    }

    @ViewBuilder private var confirmation: some View {
        Text("This permanently deletes everything in \(folder):").font(.rickBody)
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            ForEach(Self.erased, id: \.self) { item in
                Label(item, systemImage: "trash").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
        }
        .accessibilityElement(children: .combine)
        Text("Files Rick created or changed elsewhere on your Mac stay as they are. Rick restarts when it is done. This cannot be undone.").settingsFootnote()
        SettingsToggle("Also remove my API keys", footnote: "Deletes the keys saved in the Keychain for model providers. Leave this off to keep them for next time.", isOn: $alsoKeys).disabled(erasing)
        if let refusal { StatusLabel(text: "\(refusal)", tone: .error) }
        HStack(spacing: RickSpacing.sm) {
            if erasing { ProgressView().controlSize(.small); Text("Deleting…").settingsFootnote() }
            Spacer(minLength: 0)
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(erasing)
            Button("Delete everything", role: .destructive, action: erase).buttonStyle(.rick(.destructive)).disabled(erasing)
        }
    }

    @ViewBuilder private func result(_ problems: [String]) -> some View {
        if problems.isEmpty {
            Text("Everything was deleted. Rick could not restart itself, so quit it and open it again.").font(.rickBody)
        } else {
            Text("Some items could not be deleted:").font(.rickBody)
            ForEach(problems, id: \.self) { StatusLabel(text: "\($0)", tone: .error) }
            Text("Quit Rick, delete what is left in \(folder) by hand, then open it again.").settingsFootnote()
        }
        HStack {
            Spacer(minLength: 0)
            Button("Quit Rick") { exit(0) }.buttonStyle(.rick(.primary)).keyboardShortcut(.defaultAction)
        }
    }

    private func erase() {
        erasing = true; refusal = nil
        Task {
            do {
                let problems = try await core.eraseAllData(includingKeys: alsoKeys)
                if problems.isEmpty, AppRestart.afterExit() { exit(0) }
                finished = problems
            } catch {
                refusal = error.localizedDescription
                erasing = false
            }
        }
    }
}

/// The crash and hang reports macOS gave Rick. They stay in ~/.rick/logs/diagnostics; Rick sends nothing.
struct DiagnosticsSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @Environment(\.rickContentHidden) private var hidden
    @State private var files: [URL] = []
    @State private var copied = false

    private var reports: DiagnosticReports { DiagnosticReports(directory: core.home.diagnostics) }

    var body: some View {
        SettingsSection("Diagnostics") {
            SettingsRow(files.isEmpty ? "No crash or hang reports" : "\(files.count) saved reports",
                        footnote: "If Rick crashes or hangs, macOS hands the details to Rick on a later launch and Rick keeps the newest \(reports.keep) here. Nothing is uploaded; copy a report yourself if you want to share it.") {
                VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                    Button("Show in Finder") { show() }.disabled(files.isEmpty)
                        .accessibilityLabel("Show diagnostic reports in Finder")
                    Button(copied ? LocalizedStringKey("Copied") : "Copy latest report") { copyLatest() }.disabled(files.isEmpty)
                        .accessibilityLabel(copied ? LocalizedStringKey("Copied") : "Copy the latest diagnostic report")
                }
            }
        }
        .task(id: hidden) {
            guard !hidden else { return }
            files = reports.files()
        }
    }

    private func show() {
        guard let latest = files.first else { return }
        NSWorkspace.shared.activateFileViewerSelecting([latest])
    }

    private func copyLatest() {
        guard let latest = files.first else { return }
        report.perform {
            let text = try await Task.detached(priority: .userInitiated) { try String(contentsOf: latest, encoding: .utf8) }.value
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            AccessibilityNotification.Announcement(String(localized: "Copied")).post()
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}
