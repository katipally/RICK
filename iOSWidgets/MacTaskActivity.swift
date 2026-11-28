import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// A Mac task on the lock screen and in the Dynamic Island: its title, how far along it is, what state it is in, and Stop. Tapping anywhere else opens the task, or its request when it waits for an approval.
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
                    Image(systemName: state.phase.symbol).foregroundStyle(state.phase.tint).imageScale(.large)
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
                        StopButton(taskID: context.attributes.taskID, state: state)
                    }
                }
            } compactLeading: {
                Image(systemName: state.phase.symbol).foregroundStyle(state.phase.tint)
            } compactTrailing: {
                if state.stepsTotal > 0 {
                    ProgressView(value: Double(min(state.stepsDone, state.stepsTotal)), total: Double(state.stepsTotal)).progressViewStyle(.circular).tint(state.phase.tint)
                } else if state.stepsDone > 0 {
                    Text(state.stepsDone, format: .number).monospacedDigit()
                }
            } minimal: {
                Image(systemName: state.phase.symbol).foregroundStyle(state.phase.tint)
            }
            .widgetURL(context.attributes.link(for: state))
            .keylineTint(state.phase.tint)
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
                Label { Text(state.phase.title(stopping: state.stopping)) } icon: { Image(systemName: state.phase.symbol) }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(state.phase.tint)
                Spacer(minLength: 8)
                if let mac = attributes.macName { Text(verbatim: mac).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Text(verbatim: attributes.title).font(.headline).lineLimit(2)
            if !state.detail.isEmpty { Text(verbatim: state.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
            ProgressBar(state: state)
            if isStale && !state.phase.isFinished { Text("Open Rick to refresh").font(.caption).foregroundStyle(.secondary) }
            StopButton(taskID: attributes.taskID, state: state)
        }
    }
}

private struct ProgressBar: View {
    let state: RickTaskAttributes.ContentState

    var body: some View {
        if state.stepsTotal > 0 {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: Double(min(state.stepsDone, state.stepsTotal)), total: Double(state.stepsTotal)).tint(state.phase.tint)
                state.stepsText.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        } else if let steps = state.stepsText {
            steps.font(.caption).monospacedDigit().foregroundStyle(.secondary)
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
    /// A task waiting on an approval opens the request, since that is what needs the person.
    func link(for state: ContentState) -> URL? {
        URL(string: "rick://\(state.phase == .needsApproval ? "approval" : "task")/\(taskID)")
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
