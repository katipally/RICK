import RChat
import SwiftUI

struct AgentTasksView: View {
    let journal: AgentTaskJournal
    let canResume: Bool
    var focus: String?
    let onResume: (TaskRecord) -> Void
    @State private var records: [TaskRecord] = []
    @State private var expanded: Set<String> = []
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "Agent tasks", actionTitle: "Refresh") { Task { await refresh() } }
            Text("Saved goals and progress stay here after restart. Resume starts a fresh worker that checks the current app before sending input.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            if records.isEmpty {
                RickEmptyState(symbol: "checklist", title: "No saved agent tasks yet", message: "Goals and progress Rick saves while it works show up here.")
            }
            ForEach(records) { record in
                DisclosureGroup(isExpanded: Binding(get: { expanded.contains(record.id) }, set: { value in
                    if value { expanded.insert(record.id) } else { expanded.remove(record.id) }
                })) {
                    VStack(alignment: .leading, spacing: RickSpacing.sm) {
                        Text(record.goal).font(.rickBody).textSelection(.enabled)
                        Text(record.progress).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).textSelection(.enabled)
                        if let review = record.verification {
                            Text("Completion review: \(review.evidence)").font(.rickCaption).foregroundStyle(review.satisfied ? Color.rickSuccess : Color.rickWarning).textSelection(.enabled)
                        }
                        if !record.report.isEmpty {
                            Text("Worker report").font(.rickCaption.weight(.semibold))
                            Text(record.report).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).textSelection(.enabled)
                        }
                        Text("Attempt \(record.attempts) · Updated \(record.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        if !record.status.isWorking && record.status != .completed && record.status != .waiting {
                            Button("Resume with fresh observation") { onResume(record) }.disabled(!canResume)
                            if !canResume { Text("Finish the current response and clear the draft and attachments to resume.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                        }
                    }.padding(.top, RickSpacing.sm)
                } label: {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(record.goal).font(.rickRow).lineLimit(2)
                        Text(label(record)).font(.rickCaption).foregroundStyle(record.status == .completed ? Color.rickSuccess : Color.rickTextSecondary)
                    }
                }.rickCard()
            }
        }
        .onChange(of: focus, initial: true) { _, id in if let id { expanded.insert(id) } }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
    private func refresh() async {
        do {
            let latest = try await journal.list(limit: 30)
            guard !Task.isCancelled else { return }
            records = latest
        } catch { report.fail(String(localized: "Could not load saved tasks: \(error.localizedDescription)")) }
    }
    private func label(_ record: TaskRecord) -> String {
        switch (record.status, record.outcome) {
        case (.completed, _): String(localized: "Completed with end-state evidence")
        case (_, .interrupted?): String(localized: "Interrupted: review before resuming")
        case (_, .needsReview?): String(localized: "Needs review: completion unconfirmed")
        case (.queued, _): String(localized: "Restarted before acting: ready to rerun")
        case (.running, _): String(localized: "Running")
        case (.needsApproval, _): String(localized: "Waiting for your approval")
        case (.cancelled, _): String(localized: "Stopped")
        case (.failed, .limitReached?): String(localized: "Stopped at its limit")
        case (.failed, _): String(localized: "Failed")
        default: String(localized: "Waiting: continues by itself when its wait ends")
        }
    }
}
