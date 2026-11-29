import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

typealias RickState = RickTaskAttributes.ContentState

/// Rick's one Live Activity: a voice conversation, a Mac task or routine, or Rick's last reply. The Lock Screen card and the expanded island share one layout, a header (Rick's mark, the title, what it is doing, a timer or count),
/// a middle (the streaming words, or the task's detail and progress) and one row of buttons that fit the state. Compact and minimal show one glyph for the state. Black with white ink; only the buttons that end or refuse something are red.
struct MacTaskActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RickTaskAttributes.self) { context in
            ActivityRoot(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(context.state.link)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            RickGlyph(side: 22).dimmedWhenAlwaysOn()
                            TitleLine(state: state)
                            Spacer(minLength: 8)
                            Meta(state: state)
                        }
                        CardBody(state: state, isStale: context.isStale, spacing: 8)
                    }
                }
            } compactLeading: {
                StateGlyph(state: state)
            } compactTrailing: {
                CompactTrailing(state: state)
            } minimal: {
                StateGlyph(state: state)
            }
            .widgetURL(state.link)
        }
        .supplementalActivityFamilies([.small])
    }
}

// MARK: layouts

/// The Lock Screen card and what Apple Watch and CarPlay show of it: the full card, or one line of it for the small family.
private struct ActivityRoot: View {
    let state: RickState
    let isStale: Bool
    @Environment(\.activityFamily) private var family
    @Environment(\.isActivityFullscreen) private var fullscreen

    var body: some View {
        Group {
            if family == .small {
                SmallCard(state: state)
            } else {
                Card(state: state, isStale: isStale)
                .padding(.horizontal).padding(.vertical, 12)
            }
        }
        .foregroundStyle(Ink.primary)
        // StandBy fills the screen with this card from across a room, so it never reads smaller than a large text size.
        .dynamicTypeSize(fullscreen ? .xxxLarge ... .accessibility3 : .xSmall ... .accessibility1)
    }
}

/// The Lock Screen card, and the expanded island with its glyph and timer beside the camera.
private struct Card: View {
    let state: RickState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Header(state: state)
                Spacer(minLength: 8)
                Meta(state: state)
            }
            CardBody(state: state, isStale: isStale)
        }
    }
}

private struct SmallCard: View {
    let state: RickState

    var body: some View {
        HStack(spacing: 8) {
            StateGlyph(state: state).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                state.heading.font(.headline).lineLimit(1)
                state.oneLine.font(.caption).foregroundStyle(Ink.secondary).lineLimit(1).truncationMode(state.kind == .voice || state.kind == .reply ? .head : .tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// The title and what it is doing on one line, under the camera in the expanded island, where there is no height for two.
private struct TitleLine: View {
    let state: RickState

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            state.heading.font(.headline).lineLimit(1).layoutPriority(1)
            state.subheading.font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
        }
    }
}

/// Rick's mark, then what this is and what it is doing.
private struct Header: View {
    let state: RickState

    var body: some View {
        HStack(spacing: 10) {
            RickGlyph().dimmedWhenAlwaysOn()
            VStack(alignment: .leading, spacing: 1) {
                state.heading.font(.headline).lineLimit(1)
                state.subheading.font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
    }
}

/// The voice timer, or a task's step count.
private struct Meta: View {
    let state: RickState

    var body: some View {
        if state.kind == .voice, let since = state.startedAt {
            Elapsed(since: since).font(.subheadline.weight(.medium)).foregroundStyle(Ink.secondary)
        } else if state.kind != .voice, state.kind != .reply, let steps = state.stepsText {
            steps.font(.subheadline.weight(.medium)).monospacedDigit().foregroundStyle(Ink.secondary).contentTransition(.numericText())
                .accessibilityLabel(state.stepsLabel ?? Text(""))
        }
    }
}

/// The streaming words or the task's detail, then the buttons.
private struct CardBody: View {
    let state: RickState
    let isStale: Bool
    var spacing = 12.0
    @Environment(\.isLuminanceReduced) private var dim

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Middle(state: state, isStale: isStale)
            Buttons(state: state)
        }
        .id(state.kind)
        .transition(dim ? .identity : .push(from: .bottom))
    }
}

private struct Middle: View {
    let state: RickState
    let isStale: Bool

    var body: some View {
        switch state.kind {
        case .voice, .reply:
            if let tail = state.tail {
                // One line, so the card keeps the room the system gives it; the newest words stay and the oldest give way.
                Text(verbatim: tail)
                    .font(.subheadline).foregroundStyle(Ink.primary.opacity(0.88)).lineLimit(1).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .task, .routine:
            VStack(alignment: .leading, spacing: 6) {
                if isStale && !state.phase.isFinished {
                    Text("Open Rick to refresh").font(.subheadline).foregroundStyle(Ink.secondary)
                } else if !state.detail.isEmpty {
                    Text(verbatim: state.detail).font(.subheadline).foregroundStyle(Ink.primary.opacity(0.88)).lineLimit(2)
                }
                if state.stepsTotal > 0 {
                    ProgressView(value: Double(min(state.stepsDone, state.stepsTotal)), total: Double(state.stepsTotal)).tint(Ink.primary)
                        .accessibilityLabel(state.stepsLabel ?? Text(""))
                }
            }
        }
    }
}

// MARK: compact and minimal

private struct StateGlyph: View {
    let state: RickState
    @Environment(\.isLuminanceReduced) private var dim

    var body: some View {
        Image(systemName: state.symbol)
            .foregroundStyle(Ink.primary)
            .contentTransition(dim ? .identity : .symbolEffect(.replace))
            .dimmedWhenAlwaysOn()
            .accessibilityLabel(state.subheadingText)
    }
}

/// A task's progress, and Rick's mark beside a voice conversation. In landscape the compact island has no room to grow, so it gives the trailing side up.
private struct CompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    let state: RickState

    var body: some View {
        if limited {
            EmptyView()
        } else {
            switch state.kind {
            case .voice:
                RickGlyph(side: 18).dimmedWhenAlwaysOn()
            case .reply:
                EmptyView()
            case .task, .routine:
                if state.stepsTotal > 0 {
                    ProgressView(value: Double(min(state.stepsDone, state.stepsTotal)), total: Double(state.stepsTotal)).progressViewStyle(.circular).tint(Ink.primary)
                        .accessibilityLabel(state.stepsLabel ?? Text(""))
                } else if state.stepsDone > 0 {
                    Text(state.stepsDone, format: .number).monospacedDigit().contentTransition(.numericText())
                        .accessibilityLabel(state.stepsLabel ?? Text(""))
                }
            }
        }
    }
}

// MARK: buttons

/// One row of equal, rounded buttons for what the activity is: voice controls, a task's Stop with its request, or the suggested replies. Titles give way to icons when the row is too narrow, and replies wrap under one another.
private struct Buttons: View {
    let state: RickState

    var body: some View {
        switch state.kind {
        case .voice: Fitting { VoiceButtons(state: state) }
        case .reply: ReplyButtons(state: state)
        case .task, .routine: Fitting { TaskButtons(state: state) }
        }
    }
}

private struct Fitting<Row: View>: View {
    @ViewBuilder let row: Row

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { row }.labelStyle(.titleAndIcon)
            HStack(spacing: 8) { row }.labelStyle(.iconOnly)
        }
    }
}

private struct VoiceButtons: View {
    let state: RickState

    var body: some View {
        let muted = state.muted == true
        Button(intent: MuteVoiceIntent(muted: !muted)) {
            Pill(title: Text(muted ? "Unmute" : "Mute"), symbol: muted ? "mic.slash.fill" : "mic.fill", role: muted ? .prominent : .plain, state: state, button: .mute)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(muted ? .isSelected : [])
        if let link = state.link {
            Link(destination: link) { Pill(title: Text("Open"), symbol: "arrow.up.forward.app", state: state) }
        }
        Button(intent: EndVoiceIntent()) { Pill(title: Text("End"), symbol: "xmark", role: .destructive, state: state, button: .end) }
            .buttonStyle(.plain)
    }
}

private struct TaskButtons: View {
    let state: RickState

    var body: some View {
        if !state.phase.isFinished {
            Button(intent: StopMacTaskIntent(taskID: state.ref)) {
                Pill(title: Text(state.stopping ? "Stopping…" : "Stop"), symbol: "stop.fill", role: .destructive, state: state, button: .stop, spinner: !state.stopping)
            }
            .buttonStyle(.plain)
            .disabled(state.stopping)
            .accessibilityHint(Text("Stops the work on your Mac"))
            if let approval = state.approvalID {
                Button(intent: DecideApprovalIntent(approvalID: approval, allow: false)) { Pill(title: Text("Deny"), symbol: "hand.raised.fill", role: .destructive, state: state, button: .deny) }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("Declines the request without opening Rick"))
                if state.approvalInPlace == true {
                    Button(intent: DecideApprovalIntent(approvalID: approval, allow: true)) { Pill(title: Text("Approve"), symbol: "checkmark", role: .prominent, state: state, button: .approve) }
                        .buttonStyle(.plain)
                        .accessibilityHint(Text("Allows this request once without opening Rick"))
                } else if let link = URL(string: "rick://approval/\(state.ref)") {
                    Link(destination: link) { Pill(title: Text("Review"), symbol: "arrow.up.forward.app", role: .prominent, state: state) }
                        .accessibilityHint(Text("Opens Rick, which asks for your face before it allows this"))
                }
            }
        } else if let link = state.link {
            Link(destination: link) { Pill(title: Text("Open"), symbol: "arrow.up.forward.app", state: state) }
        }
    }
}

/// The suggested replies side by side, each on up to two lines, and a button to open the chat that gives up its title first.
private struct ReplyButtons: View {
    let state: RickState

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array((state.replies ?? []).prefix(RickTaskAttributes.maxReplies).enumerated()), id: \.offset) { _, reply in
                Button(intent: QuickReplyIntent(thread: state.ref, text: reply)) { Pill(title: Text(verbatim: reply), symbol: nil, state: state, button: .reply, lines: 2) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Reply: \(reply)"))
            }
            if let link = state.link {
                let hasReplies = !(state.replies ?? []).isEmpty
                if hasReplies {
                    Link(destination: link) { Pill(title: Text("Open"), symbol: "arrow.up.forward.app", state: state).labelStyle(.iconOnly) }.fixedSize(horizontal: true, vertical: false)
                } else {
                    Link(destination: link) { Pill(title: Text("Open"), symbol: "arrow.up.forward.app", state: state) }
                }
            }
        }
    }
}

/// A big rounded button. While its own press is in flight (`state.pending == button`) it shows a spinner and its label is marked invalid; every other button on the row dims and stays off.
private struct Pill: View {
    enum Role { case plain, prominent, destructive }

    let title: Text
    let symbol: String?
    var role = Role.plain
    let state: RickState
    var button: RickTaskAttributes.Pending?
    var spinner = true
    var lines = 1
    @Environment(\.isLuminanceReduced) private var dim
    @ScaledMetric(relativeTo: .body) private var height = 40
    @ScaledMetric(relativeTo: .body) private var spinnerSide = 20

    private var busy: Bool { spinner && button != nil && state.pending == button }
    private var blocked: Bool { state.pending != nil && state.pending != button }

    var body: some View {
        ZStack {
            Group {
                if let symbol { Label { title } icon: { Image(systemName: symbol) } } else { title }
            }
            .invalidatableContent()
                .opacity(busy ? 0 : 1)
            if busy { ProgressView().tint(ink).frame(width: spinnerSide, height: spinnerSide) }
        }
        .font((lines > 1 ? Font.footnote : .subheadline).weight(.semibold))
        .lineLimit(lines)
        .multilineTextAlignment(.center)
        .minimumScaleFactor(lines > 1 ? 0.75 : 0.7)
        .foregroundStyle(ink)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: height)
        .background(fill, in: Capsule())
        .opacity(blocked ? 0.4 : 1)
        .allowsHitTesting(state.pending == nil)
    }

    private var ink: Color { role == .prominent && !dim ? .black : Ink.primary }

    private var fill: Color {
        if dim { return .white.opacity(role == .plain ? 0.1 : 0.2) }
        return switch role {
        case .plain: .white.opacity(0.16)
        case .prominent: .white
        case .destructive: .red
        }
    }
}

// MARK: pieces

/// The timer counts on its own with no update. It is as wide as the longest time it will show, so it never takes the width of the row.
private struct Elapsed: View {
    let since: Date

    var body: some View {
        Text(verbatim: "00:00").hidden()
            .overlay(alignment: .trailing) {
                Text(timerInterval: since ... since.addingTimeInterval(12 * 3600), pauseTime: nil, countsDown: false, showsHours: false)
                    .multilineTextAlignment(.trailing)
            }
            .monospacedDigit()
    }
}

private enum Ink {
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.62)
}

private extension View {
    func dimmedWhenAlwaysOn() -> some View { modifier(AlwaysOnDimming()) }
}

private struct AlwaysOnDimming: ViewModifier {
    @Environment(\.isLuminanceReduced) private var dim

    func body(content: Content) -> some View { content.opacity(dim ? 0.6 : 1) }
}

// MARK: words

private extension RickState {
    var voiceNow: RickTaskAttributes.VoicePhase { muted == true ? .muted : voice ?? .listening }

    /// "2/3", or the count alone while the Mac has not planned the steps.
    var stepsText: Text? {
        if stepsTotal > 0 { return Text(verbatim: "\(min(stepsDone, stepsTotal))/\(stepsTotal)") }
        return stepsDone > 0 ? Text(stepsDone, format: .number) : nil
    }

    var stepsLabel: Text? {
        if stepsTotal > 0 { return Text("\(min(stepsDone, stepsTotal)) of \(stepsTotal) steps") }
        return stepsDone > 0 ? Text("\(stepsDone) steps") : nil
    }

    /// The glyph for the state: a microphone while listening, a waveform while Rick speaks, dots while it thinks, a pause, or a closed microphone; a bubble or sparkle for a reply; the phase for a task.
    var symbol: String {
        switch kind {
        case .voice:
            switch voiceNow {
            case .listening: "mic.fill"
            case .speaking: "waveform"
            case .thinking: "ellipsis"
            case .paused: "pause.fill"
            case .muted: "mic.slash.fill"
            }
        case .reply: phase == .running ? "sparkle" : "bubble.left.fill"
        case .task, .routine: phase.symbol
        }
    }

    var heading: Text {
        switch kind {
        case .voice: Text("Talking with Rick")
        case .reply: Text(verbatim: title.isEmpty ? "Rick" : title)
        case .task, .routine: Text(verbatim: title)
        }
    }

    var subheadingText: LocalizedStringKey {
        switch kind {
        case .voice:
            switch voiceNow {
            case .listening: "Listening"
            case .speaking: "Speaking"
            case .thinking: "Thinking"
            case .paused: "Paused"
            case .muted: "Muted"
            }
        case .reply:
            switch phase {
            case .running: "Replying"
            case .needsInput: "Suggested replies"
            default: "Replied"
            }
        case .task, .routine: phase.title(stopping: stopping)
        }
    }

    var subheading: Text {
        guard kind == .task || kind == .routine, let mac = macName else { return Text(subheadingText) }
        return Text("\(Text(subheadingText)) · \(Text(verbatim: mac))")
    }

    /// What small surfaces show under the title: the streaming words, or the task's detail, or the state.
    var oneLine: Text {
        if let tail, kind == .voice || kind == .reply { return Text(verbatim: tail) }
        if !detail.isEmpty, kind == .task || kind == .routine { return Text(verbatim: detail) }
        return Text(subheadingText)
    }
}

private extension RickTaskAttributes.Phase {
    func title(stopping: Bool) -> LocalizedStringKey {
        if stopping, !isFinished { return "Stopping…" }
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
}
