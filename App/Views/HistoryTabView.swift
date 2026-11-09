import SwiftUI

enum HistorySection: String, CaseIterable, Identifiable {
    case chats, tasks, reminders
    var id: String { rawValue }

    var label: String {
        switch self { case .chats: String(localized: "Chats"); case .tasks: String(localized: "Tasks"); case .reminders: String(localized: "Reminders") }
    }
}

/// The History tab: past conversations, the journal of its agent tasks, and Rick's reminders.
/// An open conversation takes the whole tab, so the section switch waits until it is closed.
struct HistoryTabView: View {
    @Bindable var core: RickCore
    let chat: ChatStore
    @Bindable var ui: HistoryUIState
    var onDelete: (String) -> Void
    var onContinue: (String) -> Void
    var onNewChat: () -> Void
    var onTaskResume: () -> Void
    @State private var report = SettingsReport()

    var body: some View {
        VStack(spacing: RickSpacing.md) {
            if ui.selected == nil {
                RickSegmented(label: "History section", options: HistorySection.allCases, selection: $ui.section, title: \.label)
            }
            SettingsBanner(report: report)
            switch ui.section {
            case .chats:
                HistoryView(sessions: chat.sessions, ui: ui, onDelete: onDelete, onContinue: onContinue, onNewChat: onNewChat)
                    .disabled(chat.phase != .idle)
            case .tasks:
                SettingsPage {
                    AgentTasksView(inbox: core.inbox, demo: .shared, canResume: chat.canResumeTask, focus: $ui.focusedTask, onShowHow: { DemoSession.shared.toggle(core: core) }) { record in
                        chat.resumeTask(record)
                        onTaskResume()
                    }
                }
            case .reminders:
                RemindersView(model: core.reminders, onOpenChat: onContinue, onOpenFrame: ui.showFrame, onOpenTask: { ui.focusedTask = $0; ui.section = .tasks })
            }
        }
        .environment(\.settingsReport, report)
    }
}
