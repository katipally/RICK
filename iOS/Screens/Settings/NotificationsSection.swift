import RDesign
import RHome
import RPhone
import SwiftUI
import UIKit
import UserNotifications

/// Whether iOS lets Rick notify, and which notifications it sends: its replies, and the alerts the Mac's tasks raise, by kind. A kind switched off here is dropped at the source, so CloudKit sends nothing for it.
struct NotificationsSettingsSection: View {
    @Environment(AppModel.self) private var app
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
            Toggle("Quiet hours", isOn: Binding(get: { app.settings.proactive.quietHours }, set: { on in app.settings.setProactive { $0.quietHours = on } }))
            if app.settings.proactive.quietHours {
                DatePicker("From", selection: clock(\.quietStartMinute), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: clock(\.quietEndMinute), displayedComponents: .hourAndMinute)
            }
        } header: {
            RickSectionHeader(title: "Notifications").textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("Replies come when Rick answers while the app is closed. The rest come from tasks on your Mac: a request that needs your approval, a question and a result.")
                Text("Quiet hours hold this iPhone's alerts until they end. Replies you're waiting on and requests that need your OK still come.")
            }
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
        }
    }

    private func set(_ group: NoticeAlerts.Group, on: Bool) {
        if on { muted.remove(group) } else { muted.insert(group) }
        NoticeAlerts.muted = muted
        Task { if let graph = try? await AppEnvironment.shared.resolve() { await graph.alerts?.ensure() } }
    }

    /// A quiet-hours bound, kept as minutes after midnight, as a clock time today.
    private func clock(_ bound: WritableKeyPath<ProactiveSettings, Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: app.settings.proactive[keyPath: bound] / 60, minute: app.settings.proactive[keyPath: bound] % 60, second: 0, of: .now) ?? .now },
                set: { date in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                    app.settings.setProactive { $0[keyPath: bound] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) }
                })
    }

    private func ask() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    }
}
