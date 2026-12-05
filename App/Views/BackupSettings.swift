import RHome
import SwiftUI

/// Settings > Privacy > Data and storage: back up now, when the last copy was made, and a restore that keeps a copy of what is there first.
struct BackupRows: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var restoring: Backup.Entry?

    var body: some View {
        let last: LocalizedStringKey = if let newest = core.backups.first { "Last backup \(Self.title(newest))." } else { "No backup yet." }
        SettingsRow("Back up Rick's data", footnote: "Chats, tasks, memory and settings, copied into ~/.rick/backups once a day and whenever you ask. The newest \(Backup.keptDaily) daily copies stay, and every copy you make. API keys stay in your Keychain and are never copied.") {
            Button(core.backingUp ? "Backing up…" : "Back up now") { report.perform { try await core.backUp() } }
                .disabled(core.backingUp)
        }
        SettingsRow("Restore", footnote: last) {
            Menu("Restore…") {
                ForEach(core.backups) { entry in Button(Self.title(entry)) { restoring = entry } }
            }
            .fixedSize()
            .disabled(core.backups.isEmpty)
        }
        .task { core.readBackups() }
        .heldConfirmationDialog("Restore this backup?", item: $restoring) { entry in
            Button("Restore and restart", role: .destructive) { report.attempt { try core.restore(entry) } }
        } message: { entry in
            Text("Rick first copies what it has now into a new backup, then quits, puts back the chats, tasks, memory and settings from \(Self.title(entry)), and opens again.")
        }
    }

    /// When the copy was made and why, such as "Dec 4, 2026 at 9:41 AM, daily".
    private static func title(_ entry: Backup.Entry) -> String {
        let kind = switch entry.reason {
        case Backup.daily: String(localized: "daily", comment: "Backup made automatically once a day")
        case Backup.manual: String(localized: "made by you", comment: "Backup made with Back up now")
        case Backup.beforeRestore: String(localized: "before a restore", comment: "Backup made before restoring another")
        default: String(localized: "before an update", comment: "Backup made before data from an older Rick was carried forward")
        }
        return "\(entry.date.formatted(date: .abbreviated, time: .shortened)), \(kind)"
    }
}
