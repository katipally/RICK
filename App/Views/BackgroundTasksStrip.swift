import RChat
import SwiftUI

/// The tasks handed off from the chat that are still going, or ended in the last few minutes, one row each.
struct BackgroundTasksStrip: View {
    let tasks: BackgroundTasks
    var onOpen: () -> Void = {}
    var onStopAll: () -> Void = {}

    private static let keepFinished: TimeInterval = 300
    private static let rows = 3

    @ScaledMetric(relativeTo: .body) private var iconSide = RickSize.rowMark

    /// Read at render time, so a row ages out the next time anything changes.
    var shown: [BackgroundSummary] {
        Array(tasks.items.filter { $0.isActive || Date.now.timeIntervalSince($0.updatedAt) < Self.keepFinished }.prefix(Self.rows))
    }

    var body: some View {
        let rows = shown
        if !rows.isEmpty {
            VStack(spacing: RickSpacing.xs) {
                if tasks.hasActive {
                    HStack {
                        Spacer(minLength: 0)
                        Button("Stop all", action: onStopAll).controlSize(.small).accessibilityHint("Stops every background task and everything else Rick is doing")
                    }
                }
                ForEach(rows) { row($0) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Background tasks")
        }
    }

    private func row(_ task: BackgroundSummary) -> some View {
        HStack(spacing: RickSpacing.sm) {
            icon(task).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(task.title).font(.rickRow).lineLimit(1)
                Text(detail(task).map { String(localized: "\(Self.status(task.status, outcome: task.outcome)): \($0)") } ?? Self.status(task.status, outcome: task.outcome))
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if tasks.dismissed.contains(task.id), task.question != nil { Button("Answer") { tasks.reopen(task.id) }.accessibilityHint("Shows this task's question again") }
            if task.isActive { Button("Stop") { tasks.stop(task.id) }.accessibilityHint("Stops this background task") }
            Button("Open", action: onOpen).accessibilityHint("Shows this task in Chats")
        }
        .controlSize(.small)
        .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.xs)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
    }

    /// Rick's mark while the task is running, a symbol for every other state: a queued task has nothing to animate, and each mark is a redraw.
    @ViewBuilder private func icon(_ task: BackgroundSummary) -> some View {
        if task.status == .running {
            RickMark(state: .working).frame(width: iconSide, height: iconSide)
        } else {
            Image(systemName: Self.symbol(task.status, outcome: task.outcome)).foregroundStyle(Self.tint(task.status, outcome: task.outcome))
        }
    }

    private func detail(_ task: BackgroundSummary) -> String? {
        let text = task.question ?? (task.isActive ? task.progress : task.report)
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    nonisolated static func status(_ status: TaskStatus, outcome: TaskOutcome? = nil) -> String {
        if status == .failed, outcome == .limitReached { return String(localized: "Stopped at its limit", comment: "Background task status") }
        return switch status {
        case .queued: String(localized: "Queued", comment: "Background task status")
        case .running: String(localized: "Working", comment: "Background task status")
        case .waiting: String(localized: "Waiting", comment: "Background task status")
        case .needsApproval: String(localized: "Needs approval", comment: "Background task status")
        case .needsInput: String(localized: "Asking you", comment: "Background task status")
        case .paused: String(localized: "Paused", comment: "Background task status")
        case .completed: String(localized: "Done", comment: "Background task status")
        case .failed: String(localized: "Failed", comment: "Background task status")
        case .cancelled: String(localized: "Stopped", comment: "Background task status")
        }
    }

    static func symbol(_ status: TaskStatus, outcome: TaskOutcome? = nil) -> String {
        switch status {
        case .completed: "checkmark.circle.fill"
        case .failed: outcome == .limitReached ? "exclamationmark.circle" : "exclamationmark.triangle.fill"
        case .cancelled: "stop.circle"
        case .needsApproval: "hand.raised.fill"
        case .needsInput: "questionmark.bubble.fill"
        default: "circle.dotted"
        }
    }

    static func tint(_ status: TaskStatus, outcome: TaskOutcome? = nil) -> Color {
        switch status {
        case .completed: .rickSuccess
        case .failed: outcome == .limitReached ? .rickTextSecondary : .rickError
        case .needsApproval, .needsInput: .rickWarning
        default: .rickTextSecondary
        }
    }
}
