import SwiftUI

enum HistorySection: String, CaseIterable, Identifiable {
    case chats, memory, tasks
    var id: String { rawValue }

    var label: String {
        switch self { case .chats: String(localized: "Chats"); case .memory: String(localized: "Memory"); case .tasks: String(localized: "Tasks") }
    }
}

/// The History tab: past conversations, what Rick remembers, and the journal of its agent tasks.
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
            case .memory:
                SettingsPage { MemorySettingsView(core: core) }
            case .tasks:
                SettingsPage {
                    AgentTasksView(journal: core.taskJournal, canResume: chat.canResumeTask, focus: ui.focusedTask) { record in
                        chat.resumeTask(record)
                        onTaskResume()
                    }
                }
            }
        }
        .environment(\.settingsReport, report)
    }
}
