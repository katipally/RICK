import RChat
import SwiftUI

/// The tasks handed off from the chat that are still going, or ended in the last few minutes, one row each.
struct BackgroundTasksStrip: View {
    let tasks: BackgroundTasks
    /// The chat on screen: only the tasks it handed off show, so a new chat starts clean.
    let chat: String?
    /// Opens Routines > Activity, on the given task when one was clicked.
    var onOpen: (TaskID?) -> Void = { _ in }

    static let keepFinished: TimeInterval = 300
    static let rows = 3

    @ScaledMetric(relativeTo: .body) private var iconSide = RickSize.rowMark

    private var mine: [BackgroundSummary] { tasks.handedOff(by: chat) }
    var shown: [BackgroundSummary] { tasks.shown(in: chat) }
    var hiddenCount: Int { max(mine.count - Self.rows, 0) }

    var body: some View {
        let all = mine
        let rows = Array(all.prefix(Self.rows))
        if !rows.isEmpty {
            VStack(spacing: RickSpacing.xs) {
                if all.contains(where: \.isActive) {
                    HStack {
                        Spacer(minLength: 0)
                        Button("Stop this chat’s tasks") { for task in all where task.isActive { tasks.stop(task.id) } }
                            .controlSize(.small).accessibilityHint("Stops the background tasks started from this chat")
                    }
                }
                ForEach(rows) { row($0) }
                if hiddenCount > 0 {
                    Button("+\(hiddenCount) more") { onOpen(nil) }
                        .buttonStyle(.rick(.ghost, size: .compact)).accessibilityHint("Shows every task in Routines")
                }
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
            Button("Open") { onOpen(task.id) }.accessibilityHint("Shows this task in Routines")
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
        if status == .failed, outcome == .limitReached { return String(localized: "Stopped at its limit", comment: "Status of a run that used up its budget") }
        return switch status {
        case .queued: String(localized: "Queued", comment: "Background task status")
        case .running: String(localized: "Working", comment: "Background task status")
        case .waiting: String(localized: "Waiting", comment: "Background task status")
        case .needsApproval: String(localized: "Needs approval", comment: "Background task status")
        case .needsInput: String(localized: "Asking you", comment: "Background task status")
        case .paused: String(localized: "Paused", comment: "Background task status")
        case .completed: String(localized: "run.done", defaultValue: "Done", comment: "Status of a run that finished")
        case .failed: String(localized: "Failed", comment: "Status of a run that failed")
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

extension BackgroundTasks {
    /// The tasks `chat` handed off that are active or ended in the last few minutes. Read at render time, so a row ages out the next time anything changes.
    func handedOff(by chat: String?) -> [BackgroundSummary] {
        items.filter { $0.conversation != nil && $0.conversation == chat }.filter { $0.isActive || Date.now.timeIntervalSince($0.updatedAt) < BackgroundTasksStrip.keepFinished }
    }

    /// What the strip shows for `chat`: the first rows of `handedOff(by:)`.
    func shown(in chat: String?) -> [BackgroundSummary] { Array(handedOff(by: chat).prefix(BackgroundTasksStrip.rows)) }
}
