import RCore
import SwiftUI

struct TasksView: View {
    let model: PhoneModel
    let open: (TaskID) -> Void
    @Environment(\.dismiss) private var dismiss

    private var running: [Turn] { model.feed.turns.filter(\.isLive).reversed() }
    private var earlier: [Turn] { model.feed.turns.filter { !$0.isLive }.reversed() }

    var body: some View {
        NavigationStack {
            List {
                if case .offline = model.link, !running.isEmpty {
                    Label("Your Mac is offline. These tasks are paused. Alerts still reach you.", systemImage: "moon.zzz").font(.footnote)
                }
                if !running.isEmpty { Section("Running") { ForEach(running) { row($0) } } }
                if !earlier.isEmpty { Section("Earlier") { ForEach(earlier) { row($0) } } }
            }
            .overlay { if model.feed.turns.isEmpty { ContentUnavailableView("No tasks yet", systemImage: "checklist", description: Text("Ask Rick something and it will show up here.")) } }
            .navigationTitle("Tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ turn: Turn) -> some View {
        Button { open(turn.id); dismiss() } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(turn.goal.isEmpty ? "Task" : turn.goal).lineLimit(2).foregroundStyle(.primary)
                HStack {
                    Text(turn.status.phrase)
                    Text(turn.updatedAt, format: .relative(presentation: .named))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .swipeActions { if turn.isLive { Button("Stop", role: .destructive) { Task { await model.stop(turn.id) } } } }
    }
}
