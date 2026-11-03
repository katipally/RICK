import RChat
import SwiftUI

/// The tasks handed off from the chat that are still going, or ended in the last few minutes, one row each.
struct BackgroundTasksStrip: View {
    let tasks: BackgroundTasks
    var onOpen: () -> Void = {}

    private static let keepFinished: TimeInterval = 300
    private static let rows = 3

    /// Read at render time, so a row ages out the next time anything changes.
    var shown: [BackgroundSummary] {
        Array(tasks.items.filter { $0.isActive || Date.now.timeIntervalSince($0.updatedAt) < Self.keepFinished }.prefix(Self.rows))
    }

    var body: some View {
        let rows = shown
        if !rows.isEmpty {
            VStack(spacing: RickSpacing.xs) {
                ForEach(rows) { row($0) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Background tasks")
        }
    }

    private func row(_ task: BackgroundSummary) -> some View {
        HStack(spacing: RickSpacing.sm) {
            Image(systemName: Self.symbol(task.status)).foregroundStyle(Self.tint(task.status)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(task.title).font(.rickRow).lineLimit(1)
                Text(Self.status(task.status) + (detail(task).map { ": " + $0 } ?? ""))
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if tasks.dismissed.contains(task.id), task.question != nil { Button("Answer") { tasks.reopen(task.id) }.accessibilityHint("Shows this task's question again") }
            if task.isActive { Button("Stop") { tasks.stop(task.id) }.accessibilityHint("Stops this background task") }
            Button("Open", action: onOpen).accessibilityHint("Shows this task in Settings")
        }
        .controlSize(.small)
        .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.xs)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(.black.opacity(0.3)))
    }

    private func detail(_ task: BackgroundSummary) -> String? {
        let text = task.question ?? (task.isActive ? task.progress : task.report)
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    static func status(_ status: TaskStatus) -> String {
        switch status {
        case .queued: "Queued"
        case .running: "Working"
        case .waiting: "Waiting"
        case .needsApproval: "Needs approval"
        case .needsInput: "Asking you"
        case .paused: "Paused"
        case .completed: "Done"
        case .failed: "Failed"
        case .cancelled: "Stopped"
        }
    }

    static func symbol(_ status: TaskStatus) -> String {
        switch status {
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "stop.circle"
        case .needsApproval: "hand.raised.fill"
        case .needsInput: "questionmark.bubble.fill"
        default: "circle.dotted"
        }
    }

    static func tint(_ status: TaskStatus) -> Color {
        switch status {
        case .completed: .rickSuccess
        case .failed: .rickError
        case .needsApproval, .needsInput: .rickWarning
        default: .rickTextSecondary
        }
    }
}
