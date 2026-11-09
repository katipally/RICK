import RChat
import SwiftUI

/// History > Tasks: the delegate inbox, or the detail of the task opened from it.
struct AgentTasksView: View {
    let inbox: DelegateInbox
    let demo: DemoSession
    let canResume: Bool
    @Binding var focus: String?
    let onShowHow: () -> Void
    let onResume: (TaskRecord) -> Void
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if let id = inbox.opened {
                TaskDetailView(inbox: inbox, id: id, canResumeInChat: canResume, onResumeInChat: onResume)
            } else {
                RickSectionHeader(title: "Delegate", actionTitle: "Refresh") { Task { await inbox.refresh() } }
                Text("Hand Rick a task and carry on. It works in the background and only interrupts you for a decision or when it is done.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                Button(demo.isRecording ? "Stop recording" : "Show Rick how", systemImage: demo.isRecording ? "stop.circle" : "record.circle", action: onShowHow)
                    .controlSize(.small).accessibilityHint("Rick watches you do a task once, then drafts a skill you can review")
                if let problem = demo.error { StatusLabel(text: "\(problem)", tone: .error) }
                DelegateInboxView(inbox: inbox, canResumeInChat: canResume, onResumeInChat: onResume)
            }
        }
        .onChange(of: focus, initial: true) { _, id in
            guard let id else { return }
            inbox.opened = id
            focus = nil
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await inbox.refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
}
