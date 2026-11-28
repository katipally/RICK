import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// A Mac task, a routine run or a reply waiting for an answer, on the lock screen and in the Dynamic Island: its title, how far along it is, what state it is in, and the buttons that fit it
/// (Approve and Deny while it waits on a request, the suggested replies after a reply, Stop while it runs). Tapping anywhere else opens the task, the request, or the chat.
struct MacTaskActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RickTaskAttributes.self) { context in
            LockScreenView(attributes: context.attributes, state: context.state, isStale: context.isStale)
                .padding()
                .widgetURL(context.attributes.link(for: context.state))
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    PhaseIcon(phase: state.phase, stopping: state.stopping).imageScale(.large)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let steps = state.stepsText { steps.font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(verbatim: context.attributes.title).font(.headline).lineLimit(2)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(state.phase.title(stopping: state.stopping)).font(.subheadline).foregroundStyle(state.phase.tint)
                        if !state.detail.isEmpty { Text(verbatim: state.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        ProgressBar(state: state)
                        ActionRow(attributes: context.attributes, state: state)
                    }
                }
            } compactLeading: {
                PhaseIcon(phase: state.phase, stopping: state.stopping)
            } compactTrailing: {
                CompactTrailing(state: state)
            } minimal: {
                PhaseIcon(phase: state.phase, stopping: state.stopping)
            }
            .widgetURL(context.attributes.link(for: state))
            .keylineTint(state.phase.tint)
        }
    }
}

private struct PhaseIcon: View {
    let phase: RickTaskAttributes.Phase
    let stopping: Bool

    var body: some View {
        Image(systemName: phase.symbol)
            .foregroundStyle(phase.tint)
            .accessibilityLabel(Text(phase.title(stopping: stopping)))
    }
}

/// In landscape the compact Dynamic Island has no room to grow, so the trailing side gives up its count for nothing.
private struct CompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    let state: RickTaskAttributes.ContentState

    var body: some View {
        if limited {
            EmptyView()
        } else if state.stepsTotal > 0 {
            ProgressView(value: Double(min(state.stepsDone, state.stepsTotal)), total: Double(state.stepsTotal)).progressViewStyle(.circular).tint(state.phase.tint)
                .accessibilityLabel(state.stepsText ?? Text(""))
        } else if state.stepsDone > 0 {
            Text(state.stepsDone, format: .number).monospacedDigit()
                .accessibilityLabel(state.stepsText ?? Text(""))
        }
    }
}

private struct LockScreenView: View {
    let attributes: RickTaskAttributes
    let state: RickTaskAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label { Text(state.phase.title(stopping: state.stopping)) } icon: { Image(systemName: state.phase.symbol).accessibilityHidden(true) }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(state.phase.tint)
                Spacer(minLength: 8)
                if let mac = attributes.macName { Text(verbatim: mac).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Text(verbatim: attributes.title).font(.headline).lineLimit(2)
            if !state.detail.isEmpty { Text(verbatim: state.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(state.replies?.isEmpty == false ? 4 : 2) }
            ProgressBar(state: state)
            if isStale && !state.phase.isFinished && attributes.kind != .reply { Text("Open Rick to refresh").font(.caption).foregroundStyle(.secondary) }
            ActionRow(attributes: attributes, state: state)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct ProgressBar: View {
    let state: RickTaskAttributes.ContentState

    var body: some View {
        if state.stepsTotal > 0 {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: Double(min(state.stepsDone, state.stepsTotal)), total: Double(state.stepsTotal)).tint(state.phase.tint)
                    .accessibilityLabel(state.stepsText ?? Text(""))
                state.stepsText.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        } else if let steps = state.stepsText {
            steps.font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// One row of buttons, by what the activity is waiting for: the request first, then the suggested replies, then Stop.
private struct ActionRow: View {
    let attributes: RickTaskAttributes
    let state: RickTaskAttributes.ContentState

    var body: some View {
        if let approval = state.approvalID, !state.phase.isFinished {
            ApprovalButtons(approval: approval, inPlace: state.approvalInPlace == true, task: attributes.taskID)
        } else if let replies = state.replies, !replies.isEmpty {
            ReplyButtons(thread: attributes.taskID, replies: replies)
        } else if attributes.kind != .reply {
            StopButton(taskID: attributes.taskID, state: state)
        }
    }
}

private struct ApprovalButtons: View {
    let approval: String
    let inPlace: Bool
    let task: String

    var body: some View {
        HStack(spacing: 8) {
            Button(intent: DecideApprovalIntent(approvalID: approval, allow: false)) { Text("Deny").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered).tint(.red)
                .accessibilityHint(Text("Declines the request without opening Rick"))
            if inPlace {
                Button(intent: DecideApprovalIntent(approvalID: approval, allow: true)) { Text("Approve").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.green)
                    .accessibilityHint(Text("Allows this request once without opening Rick"))
            } else if let link = URL(string: "rick://approval/\(task)") {
                Link(destination: link) { Text("Review").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint(Text("Opens Rick, which asks for your face before it allows this"))
            }
        }
    }
}

/// The suggested replies side by side when they fit, one under another when they do not, so a long one is never cut.
private struct ReplyButtons: View {
    let thread: String
    let replies: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }
            VStack(spacing: 6) { buttons }
        }
    }

    private var buttons: some View {
        ForEach(Array(replies.prefix(RickTaskAttributes.maxReplies).enumerated()), id: \.offset) { _, reply in
            Button(intent: QuickReplyIntent(thread: thread, text: reply)) { Text(verbatim: reply).lineLimit(1).frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .accessibilityLabel(Text("Reply: \(reply)"))
        }
    }
}

private struct StopButton: View {
    let taskID: String
    let state: RickTaskAttributes.ContentState

    var body: some View {
        if !state.phase.isFinished {
            Button(intent: StopMacTaskIntent(taskID: taskID)) {
                Text(state.stopping ? "Stopping" : "Stop").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(state.stopping)
            .accessibilityHint(Text("Stops the work on your Mac"))
        }
    }
}

private extension RickTaskAttributes.ContentState {
    var stepsText: Text? {
        if stepsTotal > 0 { return Text("\(min(stepsDone, stepsTotal)) of \(stepsTotal) steps") }
        return stepsDone > 0 ? Text("\(stepsDone) steps") : nil
    }
}

private extension RickTaskAttributes {
    /// A task waiting on an approval opens the request, a reply opens its chat, and anything else opens the task.
    func link(for state: ContentState) -> URL? {
        switch kind {
        case .reply?: URL(string: "rick://chat/\(taskID)")
        default: URL(string: "rick://\(state.phase == .needsApproval ? "approval" : "task")/\(taskID)")
        }
    }
}

private extension RickTaskAttributes.Phase {
    func title(stopping: Bool) -> LocalizedStringKey {
        if stopping, !isFinished { return "Stopping" }
        return switch self {
        case .queued: "Queued"
        case .running: "Working"
        case .waiting: "Waiting for your Mac"
        case .needsApproval: "Needs your OK"
        case .needsInput: "Asking you"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    var symbol: String {
        switch self {
        case .queued, .waiting: "clock"
        case .running: "circle.dotted"
        case .needsApproval: "hand.raised.fill"
        case .needsInput: "questionmark.bubble.fill"
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .stopped: "stop.circle"
        }
    }

    var tint: Color {
        switch self {
        case .queued, .waiting, .stopped: .secondary
        case .running: .accentColor
        case .needsApproval, .needsInput: .orange
        case .done: .green
        case .failed: .red
        }
    }
}
