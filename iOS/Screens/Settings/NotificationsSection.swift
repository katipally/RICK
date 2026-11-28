import RDesign
import RPhone
import SwiftUI
import UIKit
import UserNotifications

/// Whether iOS lets Rick notify, and which notifications it sends: its replies, and the alerts the Mac's tasks raise, by kind. A kind switched off here is dropped at the source, so CloudKit sends nothing for it.
struct NotificationsSettingsSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ReplyNotifier.enabledKey) private var replies = true
    @State private var status = UNAuthorizationStatus.notDetermined
    @State private var muted = NoticeAlerts.muted

    private var allowed: Bool { [.authorized, .provisional, .ephemeral].contains(status) }

    var body: some View {
        Section {
            LabeledContent("Notifications") { Text(label) }
            if status == .notDetermined {
                Button { Task { await ask() } } label: { Text("Allow notifications").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
            } else if status == .denied {
                Button { openSettings() } label: { Text("Open Settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
            }
            if allowed {
                Toggle("Rick's replies", isOn: $replies)
                ForEach(NoticeAlerts.Group.allCases) { group in
                    Toggle(title(group), isOn: Binding(get: { !muted.contains(group) }, set: { set(group, on: $0) }))
                }
            }
        } header: {
            RickSectionHeader(title: "Notifications").textCase(nil)
        } footer: {
            Text("Replies come when Rick answers while the app is closed. The rest come from tasks on your Mac: a request that needs your approval, a question, a result, and a nudge.")
        }
        .listRowBackground(Color.rickSurface)
        .task(id: scenePhase) { if scenePhase == .active { status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus } }
    }

    private var label: LocalizedStringKey {
        switch status {
        case .authorized: "On"
        case .provisional, .ephemeral: "Delivered quietly"
        case .denied: "Off in iOS"
        default: "Not asked yet"
        }
    }

    private func title(_ group: NoticeAlerts.Group) -> LocalizedStringKey {
        switch group {
        case .needsYou: "Approvals"
        case .questions: "Questions"
        case .results: "Finished and failed tasks"
        case .nudges: "Nudges"
        }
    }

    private func set(_ group: NoticeAlerts.Group, on: Bool) {
        if on { muted.remove(group) } else { muted.insert(group) }
        NoticeAlerts.muted = muted
        Task { if let graph = try? await AppEnvironment.shared.resolve() { await graph.alerts?.ensure() } }
    }

    private func ask() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    }
}
