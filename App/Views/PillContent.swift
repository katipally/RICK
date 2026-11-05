import RChat
import SwiftUI

/// A Stop button beside a pill's label: what it says to assistive tech, and what it does.
private struct PillStop {
    let help: LocalizedStringKey
    let action: () -> Void
}

extension PillState {
    /// Rick's mark for a state, wherever his status is drawn. Listening is `VoiceMark`, and every state without a mark of its own rests.
    @MainActor func mark(speechLevel: @escaping () -> Float = { 0 }) -> RickMark {
        switch self {
        case .thinking, .working, .writing: RickMark(state: .working)
        case .speaking: RickMark(live: { .speaking(level: speechLevel()) })
        case .done, .taskDone: RickMark(state: .complete)
        case .failure: RickMark(state: .error)
        default: RickMark()
        }
    }
}

/// What sits inside the pill for each state except the composer's own text field. The host draws one live copy and measures a
/// hidden `sizing` copy of the next state, so the pill hugs whatever the text and the language make of it.
struct PillContent: View {
    let state: PillState
    let chat: ChatStore
    var voice: VoiceController?
    /// The loudness of Rick's speech, 0...1, read every frame by the speaking mark.
    var speechLevel: () -> Float = { 0 }
    /// The composer's total width, which a card spans.
    let width: CGFloat
    var sizing = false
    /// A tap on the label rather than a button; set on a closed notch's pill, whose status opens the panel.
    var onOpen: (() -> Void)?
    var onContinue: () -> Void = {}
    var onBackToLatest: () -> Void = {}

    /// The last label seen, so a pill fading out never shows an empty or stale one.
    @State private var status = WorkingStatus.thinking
    @State private var notice = ""
    @ScaledMetric(relativeTo: .caption) private var markSide = RickSize.pillMark
    @ScaledMetric(relativeTo: .caption) private var voiceMarkSide = RickSize.voiceMark
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .onChange(of: tool, initial: true) { _, new in if let new { status = new } }
            .onChange(of: voice?.notice, initial: true) { _, new in if let new { notice = new } }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .hidden, .composer:
            EmptyView()
        case .listening(let stop):
            row(stop: stop ? PillStop(help: "Stop and send") { voice?.finish() } : nil) { heard }
        case .preparing:
            row(stop: PillStop(help: "Cancel dictation") { voice?.cancel() }) {
                shimmer(spoken, font: Font.rickRow.monospacedDigit())
            }
        case .notice:
            row { stateLabel("exclamationmark.circle", tint: .rickWarning) }
        case .thinking:
            row(stop: stop) { statusLabel(WorkingStatus.thinking.title) }
        case .working:
            row(stop: stop) { statusLabel(working.title) }
        case .writing:
            row(stop: stop) { statusLabel(WorkingStatus.writing.title) }
        case .speaking:
            row(stop: stop) { markLabel(state.mark(speechLevel: speechLevel)) }
        case .latest(let responding):
            button("Latest", symbol: "arrow.down", stop: responding ? stop : nil, action: onBackToLatest)
        case .continueChat:
            button("Continue", symbol: "arrow.uturn.left", action: onContinue)
        case .failure:
            failure
        case .done, .taskDone:
            row { markLabel(state.mark()) }
        case .limited:
            row { stateLabel("exclamationmark.circle", tint: .rickTextSecondary) }
        case .question:
            if let question = chat.core.backgroundTasks.activeQuestion {
                PillQuestion(question: question, tasks: chat.core.backgroundTasks, sizing: sizing)
                    .frame(width: width)
                    .id(question.id)
            }
        case .approval:
            if let pending = chat.core.approvals.current {
                PillApproval(pending: pending, approvals: chat.core.approvals, voice: chat.core.voiceApprovals, sizing: sizing)
                    .frame(width: width)
                    .id(pending.id)
            }
        }
    }

    /// The running tool's status, not Thinking or Writing, which have states of their own.
    private var tool: WorkingStatus? { chat.foregroundStatus.flatMap { $0 == .thinking || $0 == .writing ? nil : $0 } }
    private var working: WorkingStatus { tool ?? status }

    /// The live text of the states that carry one; see `PillState.spoken`.
    private var spoken: String {
        let detail = switch state {
        case .preparing: voice?.modelProgress.map { String(localized: "Preparing speech model \($0.formatted(.percent.precision(.fractionLength(0))))") }
        case .notice: voice?.notice ?? notice
        case .working: working.title
        case .taskDone: chat.core.backgroundTasks.lastFinishedTitle.map { String(localized: "Task done: \($0)") }
        default: nil as String?
        }
        return state.spoken(detail: detail) ?? ""
    }

    private var stop: PillStop? { chat.canStop ? PillStop(help: "Stop") { chat.interrupt() } : nil }

    // MARK: - Pieces

    private var edge: EdgeInsets { EdgeInsets(top: RickSpacing.sm, leading: RickSpacing.lg, bottom: RickSpacing.sm, trailing: RickSpacing.lg) }

    /// A label and, when there is one, a Stop beside it. The label gives way to Stop, never the other way round.
    private func row(stop: PillStop? = nil, @ViewBuilder label: () -> some View) -> some View {
        HStack(spacing: 0) {
            statusTap {
                label()
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spoken)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, RickSpacing.lg)
                    .padding(.trailing, stop == nil ? RickSpacing.lg : RickSpacing.xs)
                    .padding(.vertical, RickSpacing.sm)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            if let stop { stopButton(stop) }
        }
    }

    /// A plain button, since only buttons take a click on a panel that never becomes key.
    @ViewBuilder private func statusTap(@ViewBuilder _ content: () -> some View) -> some View {
        if let onOpen { Button(action: onOpen, label: content).buttonStyle(.plain).help("Open Rick").accessibilityHint("Opens Rick") } else { content() }
    }

    private func stopButton(_ stop: PillStop) -> some View {
        Button(action: stop.action) {
            HStack(spacing: RickSpacing.xs) {
                Image(systemName: "stop.fill").font(.rickRowEmphasis).symbolEffect(.pulse, isActive: !reduceMotion && !sizing)
                Text("Stop").font(.rickRow)
            }
            .foregroundStyle(Color.rickTextPrimary)
            .fixedSize()
            .padding(.leading, RickSpacing.sm).padding(.trailing, RickSpacing.lg).padding(.vertical, RickSpacing.md)
            .contentShape(Capsule())
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .help(stop.help)
        .accessibilityLabel(stop.help)
    }

    private func button(_ title: LocalizedStringKey, symbol: String, stop: PillStop? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: RickSpacing.xs) {
                    Image(systemName: symbol).font(.rickRowEmphasis).accessibilityHidden(true)
                    Text(title).font(.rickRow).lineLimit(1)
                }
                .foregroundStyle(Color.rickTextPrimary)
                .padding(EdgeInsets(top: RickSpacing.md, leading: RickSpacing.lg, bottom: RickSpacing.md, trailing: stop == nil ? RickSpacing.lg : RickSpacing.xs))
                .contentShape(Capsule())
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .layoutPriority(1)
            if let stop { stopButton(stop) }
        }
    }

    private var failure: some View {
        HStack(spacing: 0) {
            statusTap {
                markLabel(state.mark())
                    .lineLimit(1)
                    .padding(.leading, RickSpacing.lg).padding(.trailing, RickSpacing.xs).padding(.vertical, RickSpacing.sm)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            if chat.canRetry {
                Button("Retry") { chat.retryLast() }
                    .accessibilityHint("Sends your last message again")
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickRow)
                    .foregroundStyle(Color.rickTextPrimary)
                    .fixedSize()
                    .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.md)
                    .contentShape(Capsule())
                    .pointerStyle(.link)
            }
            Button { chat.dismissFailure() } label: {
                Image(systemName: "xmark")
                    .font(.rickRowEmphasis)
                    .foregroundStyle(Color.rickTextPrimary)
                    .padding(.leading, RickSpacing.xs).padding(.trailing, RickSpacing.lg).padding(.vertical, RickSpacing.md)
                    .contentShape(Capsule())
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
    }

    @ViewBuilder private var heard: some View {
        if let voice { markSlot(VoiceMark(voice: voice), side: voiceMarkSide, aspect: RickSize.voiceMarkAspect) }
        else { Color.clear.frame(width: voiceMarkSide * RickSize.voiceMarkAspect, height: voiceMarkSide) }
    }

    /// Rick's mark in a box `side` tall and `aspect` times as wide. Decorative: the label beside it says the state. The measuring copy only reserves the room, so it never ticks.
    @ViewBuilder private func markSlot<Mark: View>(_ mark: @autoclosure () -> Mark, side: CGFloat, aspect: CGFloat = 1) -> some View {
        Group { if sizing { Color.clear } else { mark().accessibilityHidden(true) } }
            .frame(width: side * aspect, height: side)
    }

    private func markLabel(_ mark: RickMark) -> some View {
        HStack(spacing: RickSpacing.xs) {
            markSlot(mark, side: markSide)
            Text(spoken).font(.rickRow).foregroundStyle(Color.rickTextPrimary)
        }
    }

    /// The icon carries the state's color; the text stays primary, since a tinted label cannot reach contrast over a bright backdrop.
    private func stateLabel(_ symbol: String, tint: Color) -> some View {
        Label { Text(spoken).foregroundStyle(Color.rickTextPrimary) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
            .font(.rickRow)
    }

    private func statusLabel(_ title: String) -> some View {
        HStack(spacing: RickSpacing.xs) {
            markSlot(state.mark(), side: markSide)
            shimmer(title)
        }
    }

    /// The measuring copy is hidden, so it holds still instead of ticking.
    private func shimmer(_ text: String, font: Font = .rickRow) -> some View {
        ShimmerText(text: text, font: font).environment(\.rickContentHidden, sizing)
    }
}

/// The approval request in the pill, with its exact text. Nothing is cut: the first line wraps, and the header, first line and
/// details scroll together inside whatever height the canvas leaves, so Deny and Allow are always on screen.
/// Allow stays disabled while a high-risk request is arming, as it always was. High risk is click-only: Return never allows it.
struct PillApproval: View {
    let pending: InlineApprovalPresenter.Pending
    let approvals: InlineApprovalPresenter
    var voice: VoiceApprovals?
    /// The measuring copy shows everything unscrolled, so the pill knows the height it wants.
    var sizing = false

    @State private var bodyHeight: CGFloat = 0

    private var request: ApprovalRequest { pending.request }
    private var isHigh: Bool { request.risk.isHighStakes }
    private var tint: Color { isHigh ? .rickWarning : .rickAccent }
    private var toolName: String { request.tool == "mcp" ? "MCP" : request.tool.capitalized }
    private var total: Int { approvals.queue.count }

    private var spokenSummary: String {
        var parts = [isHigh ? String(localized: "High risk approval needed.") : String(localized: "Approval needed.")]
        if let task = request.taskLabel { parts.append(String(localized: "Task: \(task).")) }
        parts.append("\(toolName) \(request.action).")
        if total > 1 { parts.append(String(localized: "1 of \(total).")) }
        return parts.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if sizing {
                approvalText
            } else {
                ScrollView {
                    approvalText.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
                }
                .frame(maxHeight: bodyHeight)
                .scrollBounceBehavior(.basedOnSize)
            }
            buttons
        }
        .padding(RickSpacing.md)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spokenSummary)
        .accessibilityAction(named: "Deny") { approvals.decide(.deny, for: pending.id) }
        .accessibilityAction(named: "Allow once") { if approvals.isArmed { approvals.decide(.allowOnce, for: pending.id) } }
        .accessibilityActions {
            if !request.askEveryTime {
                Button("Always allow") { if approvals.isArmed { approvals.decide(.alwaysAllow, for: pending.id) } }
            }
        }
        .onAppear {
            guard !sizing else { return }
            approvals.cardAppeared(pending.id)
            AccessibilityNotification.Announcement(String(localized: "Approval needed: \(request.headline)")).post()
        }
    }

    private var approvalText: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let label = request.taskLabel {
                Text("Task: \(label)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            header
            if !request.headline.isEmpty {
                Text(request.headline).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !request.detail.isEmpty { detail }
            if let voice { PillVoiceLine(voice: voice, request: request, sizing: sizing) }
        }
    }

    private var header: some View {
        HStack(spacing: RickSpacing.xs) {
            Image(systemName: "hand.raised.fill").foregroundStyle(tint)
            Text(toolName).font(.rickRow)
            Text(request.action).font(.rickCaption).foregroundStyle(Color.rickTextPrimary)
            Spacer(minLength: RickSpacing.sm)
            if isHigh {
                Label("High risk", systemImage: "exclamationmark.triangle.fill")
                    .font(.rickFootnote.weight(.semibold))
                    .foregroundStyle(Color.rickWarning)
            }
            if total > 1 { Text("1/\(total)").font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextPrimary) }
        }
        .lineLimit(1)
    }

    private var detail: some View {
        Text(request.detail)
            .font(isHigh || request.tool == "shell" ? Font.rickCaption.monospaced() : .rickCaption)
            .foregroundStyle(Color.rickTextPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
            .accessibilityLabel(request.tool == "shell" ? Text("Exact command") : Text("Exact details"))
            .accessibilityValue(request.detail)
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) { deny; Spacer(minLength: 0); allow }
            VStack(alignment: .trailing, spacing: RickSpacing.xs) { allow; deny }
        }
        .controlSize(.small)
    }

    private var deny: some View {
        Button("Deny") { approvals.decide(.deny, for: pending.id) }
            .buttonStyle(.rick())
            .keyboardShortcut(sizing ? nil : KeyboardShortcut.cancelAction)
            .accessibilityHint("Declines this action. Shortcut: Escape")
    }

    /// Return is only ever a shortcut on the key panel, so it never reaches another app. A held key must not allow the request that follows the one it answered.
    static func isHeldKey(_ event: NSEvent?) -> Bool { event.map { $0.type == .keyDown && $0.isARepeat } ?? false }

    private var allow: some View {
        HStack(spacing: RickSpacing.sm) {
            if !request.askEveryTime {
                Button("Always allow") { approvals.decide(.alwaysAllow, for: pending.id) }
                    .buttonStyle(.rick())
                    .accessibilityHint("Allows now and skips asking for this action in future")
            }
            Button("Allow") { if !Self.isHeldKey(NSApp.currentEvent) { approvals.decide(.allowOnce, for: pending.id) } }
                .keyboardShortcut(sizing || isHigh ? nil : KeyboardShortcut.defaultAction)
                .buttonStyle(.rick(isHigh ? .destructive : .primary))
                .accessibilityHint(isHigh ? Text("Allows this action once. High risk, click only") : Text("Allows this action once. Shortcut: Return"))
        }
        .disabled(!approvals.isArmed)
    }
}

/// A background task's question in the pill: its text, the answers it offered, and a field for any other. The answer resumes the task.
struct PillQuestion: View {
    let question: BackgroundTasks.Question
    let tasks: BackgroundTasks
    /// The measuring copy shows everything unscrolled, so the pill knows the height it wants.
    var sizing = false

    @State private var reply = ""
    @State private var bodyHeight: CGFloat = 0

    private var typed: String { reply.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var answered: Bool { tasks.answering.contains(question.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if sizing {
                questionText
            } else {
                ScrollView {
                    questionText.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
                }
                .frame(maxHeight: bodyHeight)
                .scrollBounceBehavior(.basedOnSize)
            }
            if !question.options.isEmpty { options }
            field
        }
        .disabled(answered)
        .padding(RickSpacing.md)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question from the task \(question.title). \(question.text)")
        .onAppear {
            guard !sizing else { return }
            AccessibilityNotification.Announcement(String(localized: "Question: \(question.text)")).post()
        }
    }

    private var questionText: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(spacing: RickSpacing.xs) {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(Color.rickAccent)
                Text("Task: \(question.title)").font(.rickRow).lineLimit(1)
            }
            Text(question.text).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var options: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.xs) { choices }
            VStack(alignment: .leading, spacing: RickSpacing.xs) { choices }
        }
        .controlSize(.small)
    }

    private var choices: some View {
        ForEach(question.options, id: \.self) { option in
            Button(option) { tasks.answer(question.id, text: option) }.buttonStyle(.rick())
        }
    }

    private var field: some View {
        HStack(spacing: RickSpacing.sm) {
            TextField("Your answer", text: $reply)
                .textFieldStyle(.roundedBorder)
                .onSubmit(send)
            Button("Answer", action: send)
                .buttonStyle(.rick(.primary))
                .disabled(typed.isEmpty)
            Button("Dismiss") { tasks.dismiss(question.id) }
                .buttonStyle(.rick())
                .help("Keep the task waiting and answer later from its row")
        }
        .controlSize(.small)
    }

    private func send() {
        guard !typed.isEmpty else { return }
        tasks.answer(question.id, text: typed)
        reply = ""
    }
}

/// What Rick said aloud about this request and what it heard, with the time left to answer. Wraps like the text above it.
struct PillVoiceLine: View {
    let voice: VoiceApprovals
    let request: ApprovalRequest
    /// The measuring copy holds still instead of ticking.
    var sizing = false

    var body: some View {
        if let exchange = voice.exchange, exchange.request == request {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text("Rick says: \(exchange.said)")
                if let heard = exchange.heard { Text("Heard: \(heard)") }
                if case .waiting(_, let until) = voice.status { waiting(until: until) }
            }
            .font(.rickCaption)
            .foregroundStyle(Color.rickTextSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func waiting(until: Date) -> some View {
        if sizing { Text("Waiting for your voice 25 s").monospacedDigit() }
        else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Waiting for your voice \(max(Int(until.timeIntervalSince(context.date).rounded(.up)), 0)) s").monospacedDigit()
            }
        }
    }
}
