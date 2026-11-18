import RChat
import SwiftUI

/// Chats > Tasks: the delegate inbox, or the detail of the task opened from it. The chats list keeps the inbox fresh.
struct AgentTasksView: View {
    let inbox: DelegateInbox
    let canResume: Bool
    var query = ""
    @Binding var focus: String?
    let onResume: (TaskRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if let id = inbox.opened {
                TaskDetailView(inbox: inbox, id: id, canResumeInChat: canResume, onResumeInChat: onResume)
            } else {
                RickSectionHeader(title: "Delegate", actionTitle: "Refresh") { Task { await inbox.refresh() } }
                Text("Hand Rick a task and carry on. It works in the background and only interrupts you for a decision or when it is done.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                DelegateInboxView(inbox: inbox, query: query, canResumeInChat: canResume, onResumeInChat: onResume)
            }
        }
        .onChange(of: focus, initial: true) { _, id in
            guard let id else { return }
            inbox.opened = id
            focus = nil
        }
    }
}
