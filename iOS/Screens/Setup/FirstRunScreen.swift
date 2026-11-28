import RDesign
import RModels
import SwiftUI
import UIKit
import UserNotifications

/// Shown once over everything: what is ready on this iPhone and what is not. Every row reads a real state from the models or the system, and none of them blocks chatting.
/// Nothing here touches the network: the checks are the sync status, the saved key, the Mac's last presence and the notification setting.
struct FirstRunScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var notifications: UNAuthorizationStatus?

    private enum Check {
        case ready, attention, pending

        var symbol: String {
            switch self {
            case .ready: "checkmark.circle.fill"
            case .attention: "exclamationmark.circle.fill"
            case .pending: "circle.dashed"
            }
        }

        var tone: RickTone {
            switch self {
            case .ready: .success
            case .attention: .warning
            case .pending: .neutral
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: RickSpacing.xl) {
                VStack(spacing: RickSpacing.md) {
                    RickMarkView(state: .idle, size: RickSize.voiceMark).accessibilityHidden(true)
                    Text("Rick is ready on this \(UIDevice.current.localizedModel)").font(.rickDisplay).multilineTextAlignment(.center).foregroundStyle(Color.rickTextPrimary).accessibilityAddTraits(.isHeader)
                    Text("Same Rick as on your Mac. Everything stays in your iCloud.").font(.rickBody).multilineTextAlignment(.center).foregroundStyle(Color.rickTextSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: RickSpacing.md) {
                    iCloudRow
                    keyRow
                    macRow
                    notificationsRow
                }
                if app.work.mac == nil { Text("No Mac nearby? Rick still chats, remembers and plans here.").font(.rickCaption).multilineTextAlignment(.center).foregroundStyle(Color.rickTextTertiary) }
            }
            .padding(RickSpacing.lg)
            .frame(maxWidth: RickSize.sheetMin * 2)
            .frame(maxWidth: .infinity)
        }
        .background(Color.rickSolid)
        .safeAreaInset(edge: .bottom) {
            Button { app.sheet = nil } label: { Text("Start chatting").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                .buttonStyle(.rick(.primary))
                .padding(RickSpacing.lg)
                .frame(maxWidth: RickSize.sheetMin * 2)
                .frame(maxWidth: .infinity)
                .background(Color.rickSolid)
        }
        .task { await app.settings.refresh() }
        .task(id: scenePhase) { if scenePhase == .active { notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus } }
    }

    // MARK: rows

    private var iCloudRow: some View {
        let (check, message): (Check, LocalizedStringKey) = switch app.sync.status {
        case .unavailable(.noAccount): (.attention, "Not signed in. Sign in to iCloud in Settings to sync chats, memory and routines. Rick still works here.")
        case .unavailable(.restricted): (.attention, "iCloud is restricted on this \(UIDevice.current.localizedModel). Rick still works here.")
        case nil: (.pending, "Checking iCloud…")
        case .idle, .syncing: (.ready, "Signed in. Chats, memory and routines sync.")
        default: (.pending, "Waiting to reach iCloud. Rick still works here.")
        }
        return row("iCloud", check, message) {
            if case .unavailable(.noAccount) = app.sync.status { settingsButton }
        }
    }

    @ViewBuilder
    private var keyRow: some View {
        switch (app.settings.apiKeyState, app.settings.selectedProvider) {
        case (.present(synced: true), _): row("Model key", .ready, "Found in iCloud Keychain. Nothing to paste.") {}
        case (.present(synced: false), _): row("Model key", .ready, "Saved on this \(UIDevice.current.localizedModel).") {}
        case (.missing, let provider?):
            row("Model key", .attention, "No key for \(provider.company) yet. Add one to chat from here.") { APIKeyEntry(provider: provider) }
        case (.missing, nil):
            row("Model key", .attention, "Pick a model, then add its key.") {
                Button { openSettings() } label: { Text("Open settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }.buttonStyle(.rick(.secondary))
            }
        }
    }

    @ViewBuilder
    private var macRow: some View {
        if let mac = app.work.mac {
            let (check, message): (Check, LocalizedStringKey) = switch mac.state {
            case .online: (.ready, "Online. Rick can use it for desktop work.")
            case .onBattery: (.ready, "Online, on battery. Rick can use it for desktop work.")
            case .lowPower: (.ready, "Online, in low power mode. Rick can use it for desktop work.")
            case .asleep: (.pending, "Asleep. Work for it waits until it wakes.")
            case .notRunning: (.pending, "Rick is not running on it. Open Rick there to use it for desktop work.")
            case .unknown: (.pending, "Status unknown. Open Rick there to use it for desktop work.")
            }
            row(LocalizedStringKey(mac.name), check, message) {}
        } else {
            row("Your Mac", .pending, "None seen yet. Open Rick on your Mac and sign in to the same iCloud.") {}
        }
    }

    private var notificationsRow: some View {
        let state = notifications
        let check: Check = switch state {
        case .authorized?, .provisional?, .ephemeral?: .ready
        case .denied?: .attention
        default: .pending
        }
        let message: LocalizedStringKey = switch state {
        case .authorized?, .provisional?, .ephemeral?: "On. You will hear about approvals and finished work."
        case .denied?: "Off. Turn them on in Settings to hear about approvals and finished work."
        default: "For approvals and finished work."
        }
        return row("Notifications", check, message) {
            if state == .notDetermined {
                Button {
                    Task {
                        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                        notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                    }
                } label: { Text("Turn on").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
            } else if state == .denied { settingsButton }
        }
    }

    private func row<Actions: View>(_ title: LocalizedStringKey, _ check: Check, _ message: LocalizedStringKey, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            Image(systemName: check.symbol).font(.rickLead).foregroundStyle(check.tone.color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                Text(message).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                actions()
            }
        }
        .rickCard(.tile)
        .accessibilityElement(children: .contain)
    }

    private var settingsButton: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: { Text("Open settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
            .buttonStyle(.rick(.secondary))
    }

    private func openSettings() {
        app.sheet = nil
        app.route.append(.settings)
    }
}
