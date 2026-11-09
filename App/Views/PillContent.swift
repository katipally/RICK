import RChat
import RComputer
import RHome
import RMeetings
import SwiftUI

/// What stops a pill's state: what the button says to assistive tech, whether Esc does it too (so the pill hints at it), and what it does.
private struct PillStop {
    let help: LocalizedStringKey
    var esc = true
    let action: () -> Void
}

extension PillState {
    /// Rick's mark for a state, wherever his status is drawn. Listening is `VoiceMark`, and every state without a mark of its own rests.
    @MainActor func mark(speechLevel: @escaping () -> Float = { 0 }) -> RickMark {
        switch self {
        case .thinking, .working, .writing, .meetingProcessing: RickMark(state: .working)
        case .speaking: RickMark(live: { .speaking(level: speechLevel()) })
        case .done, .taskDone, .replyReady: RickMark(state: .complete)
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
    /// The panel has the keyboard, so Esc stops a run; a closed notch's does not, and the pill hints at nothing it cannot do.
    var escStops = false
    var sizing = false
    /// Rick is saying a reply aloud, so its pill shows the voice and Stop.
    var speaking = false
    /// The reply has waited long enough in the closed pill to say how to read it.
    var hint = false
    /// A tap on the label rather than a button; set on a closed notch's pill, whose status opens the panel.
    var onOpen: (() -> Void)?
    var onContinue: () -> Void = {}
    var onBackToLatest: () -> Void = {}

    /// The last label seen, so a pill fading out never shows an empty or stale one.
    @State private var status = WorkingStatus.thinking
    @State private var notice = ""
    @State private var lastNoticeAction: NoticeAction?
    /// Set by the pointer; a test starts it true, since SwiftUI's hover follows only the real mouse.
    @State var hovering = false
    /// The host's pointer is over the pill, for the measuring copy, which hears no hover of its own.
    var pointerOver = false
    /// How small Stop starts when it comes in, and how much brighter it gets under the pointer.
    private static let stopRestScale: CGFloat = 0.8
    private static let stopLift = 0.12
    @ScaledMetric(relativeTo: .caption) private var scaledMark = RickSize.pillMark
    @ScaledMetric(relativeTo: .caption) private var scaledVoiceMark = RickSize.voiceMark
    @State private var overStop = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // On the whole content, not each row: a row swapped out under the pointer, as clicking Stop does, never hears the pointer leave.
        content
            .onHover { hovering = $0 }
            // The panel opening or closing moves the pill out from under a still pointer, which reports no exit either.
            .onChange(of: escStops) { hovering = false }
            .onChange(of: tool, initial: true) { _, new in if let new { status = new } }
            .onChange(of: voice?.notice, initial: true) { _, new in if let new { (notice, lastNoticeAction) = (new, voice?.noticeAction) } }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .hidden, .composer:
            EmptyView()
        case .listening(let stop):
            row(stop: stop ? PillStop(help: "Stop and send") { voice?.finish() } : nil) { heard }
        case .preparing:
            row(stop: PillStop(help: "Cancel dictation") { voice?.cancel() }) {
                shimmer(spoken, font: Font.rickStatus.monospacedDigit())
            }
        case .notice:
            row(action: noticeAction) { stateLabel("exclamationmark.circle", tint: .rickWarning) }
        // One branch, so the mark keeps its identity between the three and only the label changes.
        case .thinking, .working, .writing:
            row(stop: stop, markLed: true) { statusLabel(spoken) }
        case .speaking:
            row(stop: stop ?? speakingStop, markLed: true, alone: true) { markSlot(state.mark(speechLevel: speechLevel), side: markSide) }
        case .reply(let text):
            row(stop: speaking ? stop ?? speakingStop : stop, markLed: true) {
                HStack(spacing: markGap) {
                    markSlot(speaking ? RickMark(live: { .speaking(level: speechLevel()) }) : RickMark(), side: markSide)
                    PillReplyText(text: text, chat: chat, sizing: sizing).id(text)
                }
            }
        case .replyReady:
            row(markLed: true) {
                HStack(spacing: markGap) {
                    markSlot(state.mark(), side: markSide)
                    HStack(spacing: RickSpacing.xs) {
                        Text(spoken).font(.rickStatus).foregroundStyle(Color.rickTextPrimary)
                        if hint { Text("Hover the notch to read").font(.rickStatus).foregroundStyle(Color.rickTextSecondary) }
                    }
                }
            }
        case .latest(let responding):
            button("Latest", symbol: "arrow.down", stop: responding ? stop : nil, action: onBackToLatest)
        case .continueChat:
            button("Continue this chat", symbol: "arrow.uturn.left", action: onContinue)
        case .failure:
            failure
        case .done, .taskDone:
            row(markLed: true) { markLabel(state.mark()) }
        case .limited:
            row { stateLabel("exclamationmark.circle", tint: .rickTextSecondary) }
        case .meetingPrompt:
            meetingPrompt
        case .paused:
            paused
        case .meetingRecording:
            row(stop: PillStop(help: "Stop recording", esc: false) { chat.core.meetings?.stop() }) { recordingLabel }
        case .meetingProcessing:
            row(markLed: true) { statusLabel(spoken) }
        case .suggestion:
            suggestionPill
        case .suggestionCard:
            SuggestionCardView(center: chat.core.proactive, sizing: sizing)
                .frame(width: width)
                .id(chat.core.proactive.current?.id)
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

    /// What the notice offers; once the notice is gone, what the last one did, so a pill fading out keeps its button.
    private var noticeAction: NoticeAction? { voice?.notice == nil ? lastNoticeAction : voice?.noticeAction }

    /// The running tool's status, not Thinking or Writing, which have states of their own.
    private var tool: WorkingStatus? { chat.foregroundStatus.flatMap { $0 == .thinking || $0 == .writing ? nil : $0 } }
    private var working: WorkingStatus { tool ?? status }

    /// The live text of the states that carry one; see `PillState.spoken`.
    private var spoken: String {
        let detail = switch state {
        case .preparing: voice?.modelProgress.map { String(localized: "Preparing speech model \($0.formatted(.percent.precision(.fractionLength(0))))") }
        case .notice: voice?.notice ?? notice
        case .working: working.onMac ? chat.core.computerUse.line(after: working.title) : working.title
        case .taskDone: chat.core.backgroundTasks.lastFinishedTitle.map { String(localized: "Task done: \($0)") }
        default: nil as String?
        }
        return state.spoken(detail: detail) ?? ""
    }

    /// Where a run in an app can be stopped without the pill: the shortcut works from anywhere.
    private var stopTip: String { (state == .working || state == .paused) && working.onMac && chat.core.computerUse.app != nil ? ComputerUseStatus.stopTip : "" }

    private var stop: PillStop? { chat.canStop ? PillStop(help: "Stop", esc: escStops) { chat.interrupt() } : nil }

    private var speakingStop: PillStop {
        PillStop(help: "Stop speaking", esc: escStops) { if chat.isRevealing { chat.interrupt() } else { chat.onInterrupt?() } }
    }

    // MARK: - Pieces

    /// Rick's mark and the voice mark, scaled with text size but never past what fits a one-line pill with its vertical padding.
    private var markSide: CGFloat { min(scaledMark, PillFit.lineHeight - 2 * RickSpacing.sm) }
    private var voiceMarkSide: CGFloat { min(scaledVoiceMark, PillFit.lineHeight - 2 * RickSpacing.sm) }
    /// Rick's mark sits centred in the pill's left cap, and a label with nothing after it ends half a pill height from the right edge.
    private var capInset: CGFloat { (PillFit.lineHeight - markSide) / 2 }
    private var capEnd: CGFloat { PillFit.lineHeight / 2 }
    private var markGap: CGFloat { NotchMetrics.markGap * PillFit.lineHeight }

    /// A label and, when there is one, a Stop beside it. The label gives way to Stop, never the other way round.
    /// An `action` is a button after the label; its `help` is the label's full explanation, for the tooltip and for assistive tech.
    /// `markLed` is a label that starts with Rick's mark, which then sits in the left cap; `alone` is the mark and nothing else, which sits in the right cap too, so the pill is as wide as it is tall.
    private func row(stop: PillStop? = nil, action: NoticeAction? = nil, markLed: Bool = false, alone: Bool = false, @ViewBuilder label: () -> some View) -> some View {
        let slot = shown(stop)
        return HStack(spacing: 0) {
            statusTap {
                label()
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(action?.help ?? spoken)
                    .help(action?.help ?? stopTip)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, markLed ? capInset : RickSpacing.lg)
                    .padding(.trailing, slot != nil || action != nil ? RickSpacing.sm : alone ? capInset : markLed ? capEnd : RickSpacing.lg)
                    .padding(.vertical, RickSpacing.sm)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            if let action { actionButton(action) }
            if let stop { stopKey(stop, reserved: slot != nil) }
        }
        .modifier(HoverSpring(active: pointerIn && !sizing))
        .hiddenStop(slot == nil ? stop : nil)
    }

    /// The pointer is over the pill, or has only just left it (see `HoverHold`).
    private var pointerIn: Bool { hovering || pointerOver }

    /// Where Esc stops, its keycap shows at rest so the slot is never empty; where it does not, Stop only takes room while the pointer is over the pill, which grows to fit it.
    private func shown(_ stop: PillStop?) -> PillStop? {
        stop.flatMap { $0.esc || pointerIn ? $0 : nil }
    }

    /// A plain button, since only buttons take a click on a panel that never becomes key.
    @ViewBuilder private func statusTap(@ViewBuilder _ content: () -> some View) -> some View {
        if let onOpen { Button(action: onOpen, label: content).buttonStyle(.plain).help("Open Rick").accessibilityHint("Opens Rick") } else { content() }
    }

    private func actionButton(_ action: NoticeAction) -> some View {
        Button(action.title) {
            NSWorkspace.shared.open(action.url)
            voice?.cancel()
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .font(.rickRow)
        .foregroundStyle(Color.rickTextPrimary)
        .fixedSize()
        .padding(.leading, RickSpacing.sm).padding(.trailing, RickSpacing.lg).padding(.vertical, RickSpacing.md)
        .contentShape(Capsule())
        .pointerStyle(.link)
        .help(action.help)
    }

    /// An Esc keycap at rest, swapped for a Stop button of the same size while the pointer is over the pill, so hovering never moves the label.
    /// Where Esc does not stop, the slot is closed until the pointer comes (`reserved`) and opens on the row's spring.
    private func stopKey(_ stop: PillStop, reserved: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: RickRadius.chip, style: .continuous)
        let live = pointerIn
        let settled = live || reduceMotion
        return OpenSlot(open: reserved ? 1 : 0) {
            Text(verbatim: "esc")
                .font(.rickCaptionMedium)
                .foregroundStyle(Color.rickTextSecondary)
                .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.xxs)
                .background(shape.fill(Color.rickSurface))
                .overlay(shape.strokeBorder(Color.rickStroke))
                .opacity(stop.esc && !live ? 1 : 0)
                .accessibilityHidden(true)
                .overlay {
                    Button(action: stop.action) {
                        Image(systemName: "stop.fill")
                            .font(.rickCaptionMedium)
                            .symbolEffect(.pulse, isActive: !reduceMotion && !sizing && live)
                            .foregroundStyle(Color.rickTextPrimary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(shape.fill(overStop ? Color.rickSurfaceActive.mix(with: Color.rickTextPrimary, by: Self.stopLift) : Color.rickSurfaceActive))
                            .rickAnimation(RickMotion.micro, value: overStop)
                            .contentShape(Rectangle().inset(by: -RickSpacing.sm))
                    }
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .onHover { overStop = $0 }
                    .compositingGroup()
                    .blur(radius: settled ? 0 : RickMotion.Pill.blur)
                    .scaleEffect(settled ? 1 : Self.stopRestScale, anchor: .leading)
                    .opacity(live ? 1 : 0)
                    .allowsHitTesting(live)
                    .help(stop.help)
                    .accessibilityLabel(stop.help)
                    .accessibilityHidden(!reserved)
                }
                .padding(.trailing, RickSpacing.lg)
        }
    }

    private func button(_ title: LocalizedStringKey, symbol: String, stop: PillStop? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: RickSpacing.xs) {
                    Image(systemName: symbol).font(.rickRowEmphasis).accessibilityHidden(true)
                    Text(title).font(.rickRow).lineLimit(1)
                }
                .foregroundStyle(Color.rickTextPrimary)
                .padding(EdgeInsets(top: RickSpacing.md, leading: RickSpacing.lg, bottom: RickSpacing.md, trailing: shown(stop) == nil ? RickSpacing.lg : RickSpacing.sm))
                .contentShape(Capsule())
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .layoutPriority(1)
            if let stop { stopKey(stop, reserved: shown(stop) != nil) }
        }
        .modifier(HoverSpring(active: pointerIn && !sizing))
        .hiddenStop(shown(stop) == nil ? stop : nil)
    }

    /// The offer to record a call. Only buttons take a click on a closed notch, so both answers are buttons beside the label.
    @ViewBuilder private var meetingPrompt: some View {
        if let offer = chat.core.meetings?.prompt {
            HStack(spacing: 0) {
                statusTap {
                    Label { Text("Record “\(offer.title)”?").foregroundStyle(Color.rickTextPrimary) } icon: { Image(systemName: "record.circle").foregroundStyle(Color.rickAccent) }
                        .font(.rickStatus)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, RickSpacing.lg).padding(.trailing, RickSpacing.sm).padding(.vertical, RickSpacing.sm)
                        .contentShape(Rectangle())
                }
                .layoutPriority(1)
                meetingAnswer("Record", hint: "Starts recording this call") { chat.core.meetings?.accept(offer.id) }
                meetingAnswer("Not now", hint: "Doesn’t record this call") { chat.core.meetings?.decline(offer.id) }
                    .padding(.trailing, RickSpacing.sm)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Record \(offer.title) from \(offer.appName)?")
            .onAppear {
                guard !sizing else { return }
                AccessibilityNotification.Announcement(String(localized: "Record the meeting “\(offer.title)”?")).post()
            }
        }
    }

    private func meetingAnswer(_ title: LocalizedStringKey, hint: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.rick(.ghost, size: .bare))
            .font(.rickRow)
            .foregroundStyle(Color.rickTextPrimary)
            .fixedSize()
            .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.md)
            .contentShape(Capsule())
            .pointerStyle(.link)
            .accessibilityHint(hint)
    }

    /// The run waits for the person, who moved the mouse or pressed a key. Only buttons take a click on a closed notch, so Resume and Stop are buttons beside the label.
    private var paused: some View {
        HStack(spacing: 0) {
            statusTap {
                stateLabel("hand.raised.fill", tint: .rickWarning)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spoken)
                    .help(stopTip)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, RickSpacing.lg).padding(.trailing, RickSpacing.sm).padding(.vertical, RickSpacing.sm)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            HStack(spacing: 0) {
                meetingAnswer("Resume", hint: "Rick looks at the screen again, then carries on") { TaskControl.shared.release(TaskControl.chat) }
                if chat.canStop { meetingAnswer("Stop", hint: "Ends this run") { chat.interrupt() } }
            }
            .padding(.trailing, RickSpacing.sm)
        }
        .accessibilityElement(children: .contain)
    }

    /// The compact suggestion: its icon and title open the card, and the cross is Not now. Only buttons take a click on a closed notch, so both are buttons.
    @ViewBuilder private var suggestionPill: some View {
        if let item = chat.core.proactive.current {
            HStack(spacing: 0) {
                statusTap {
                    SuggestionPillLabel(item: item, more: chat.core.proactive.more)
                        .padding(.leading, RickSpacing.lg).padding(.trailing, RickSpacing.sm).padding(.vertical, RickSpacing.sm)
                        .contentShape(Rectangle())
                }
                .layoutPriority(1)
                Button { chat.core.proactive.notNow(id: item.id) } label: {
                    Image(systemName: "xmark")
                        .font(.rickRowEmphasis)
                        .foregroundStyle(Color.rickTextPrimary)
                        .padding(.leading, RickSpacing.xs).padding(.trailing, RickSpacing.lg).padding(.vertical, RickSpacing.md)
                        .contentShape(Capsule())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .help("Not now")
                .accessibilityLabel("Not now")
                .accessibilityHint("Hides this suggestion and asks again later")
            }
        }
    }

    /// A red dot and the time since the meeting began, counted by the system so nothing here ticks.
    private var recordingLabel: some View {
        Label {
            if case .recording(_, _, let since) = chat.core.meetings?.state { Text(since, style: .timer).monospacedDigit().foregroundStyle(Color.rickTextPrimary) }
            else { Text(spoken).foregroundStyle(Color.rickTextPrimary) }
        } icon: {
            Image(systemName: "record.circle.fill").symbolEffect(.pulse, isActive: !reduceMotion && !sizing).foregroundStyle(Color.rickError)
        }
        .font(.rickStatus)
    }

    private var failure: some View {
        HStack(spacing: 0) {
            statusTap {
                markLabel(state.mark())
                    .lineLimit(1)
                    .padding(.leading, capInset).padding(.trailing, RickSpacing.xs).padding(.vertical, RickSpacing.sm)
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
        HStack(spacing: markGap) {
            markSlot(mark, side: markSide)
            Text(spoken).font(.rickStatus).foregroundStyle(Color.rickTextPrimary)
        }
    }

    /// The icon carries the state's color; the text stays primary, since a tinted label cannot reach contrast over a bright backdrop.
    private func stateLabel(_ symbol: String, tint: Color) -> some View {
        Label { Text(spoken).foregroundStyle(Color.rickTextPrimary) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
            .font(.rickStatus)
    }

    private func statusLabel(_ title: String) -> some View {
        HStack(spacing: markGap) {
            markSlot(state.mark(), side: markSide)
            shimmer(title)
        }
    }

    /// The measuring copy is hidden, so it holds still instead of ticking.
    private func shimmer(_ text: String, font: Font = .rickStatus) -> some View {
        ShimmerText(text: text, font: font).environment(\.rickContentHidden, sizing)
    }
}

/// The room a child takes, `open` of its width: 0 is no room and 1 all of it. The child is always laid out whole, so only the space around it moves.
private struct OpenSlot: Layout {
    var open: CGFloat

    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let child = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: child.width * max(0, open), height: child.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
    }
}

/// The one spring for Stop coming and going: the slot's width, the label's padding and the button ride it together, in step with the pill widening around them.
private struct HoverSpring: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        content.rickAnimation(RickMotion.Role.morph, value: active)
    }
}

private extension View {
    /// Keeps a Stop that takes no room at rest reachable from assistive tech, without changing the content's identity as it comes and goes.
    func hiddenStop(_ stop: PillStop?) -> some View {
        accessibilityActions { if let stop { Button(stop.help, action: stop.action) } }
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
    /// A computer-use request names its app the way the model did, often by bundle id; the card says what Finder calls it. Other tools show their exact text.
    private func shown(_ text: String) -> String { request.tool == "computer" ? WorkingStatus.namingApps(in: text) : text }
    private var headline: String { shown(request.headline) }
    private var detailText: String { shown(request.detail) }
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
            AccessibilityNotification.Announcement(String(localized: "Approval needed: \(headline)")).post()
        }
    }

    private var approvalText: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let label = request.taskLabel {
                Text("Task: \(label)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            header
            if !headline.isEmpty {
                Text(headline).font(.rickBody).foregroundStyle(Color.rickTextPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !detailText.isEmpty { detail }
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
        Text(detailText)
            .font(isHigh || request.tool == "shell" ? Font.rickCaption.monospaced() : .rickCaption)
            .foregroundStyle(Color.rickTextPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
            .accessibilityLabel(request.tool == "shell" ? Text("Exact command") : Text("Exact details"))
            .accessibilityValue(detailText)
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
/// The lines it has shown stay laid out, hidden, once the exchange or the countdown ends, so Deny and Allow never move under the pointer.
struct PillVoiceLine: View {
    let voice: VoiceApprovals
    let request: ApprovalRequest
    /// The measuring copy holds still instead of ticking.
    var sizing = false

    private struct Spoken: Equatable { var said: String; var heard: String? }
    @State private var kept: Spoken?

    private var current: Spoken? {
        guard let exchange = voice.exchange, exchange.request == request else { return nil }
        return Spoken(said: exchange.said, heard: exchange.heard)
    }

    private var waitingUntil: Date? { if case .waiting(_, let until) = voice.status { until } else { nil } }

    var body: some View {
        Group {
            if let spoken = current ?? kept {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text("Rick says: \(spoken.said)")
                    Text("Heard: \(spoken.heard ?? " ")").opacity(spoken.heard == nil ? 0 : 1)
                    waiting(until: waitingUntil)
                }
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(current == nil ? 0 : 1)
                .accessibilityElement(children: .combine)
                .accessibilityHidden(current == nil)
            }
        }
        .onChange(of: current, initial: true) { _, new in if let new { kept = new } }
    }

    @ViewBuilder private func waiting(until: Date?) -> some View {
        if sizing || until == nil { Text("Waiting for your voice 25 s").monospacedDigit().opacity(until == nil ? 0 : 1) }
        else if let until {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Waiting for your voice \(max(Int(until.timeIntervalSince(context.date).rounded(.up)), 0)) s").monospacedDigit()
            }
        }
    }
}

/// A short reply in the closed pill, in one line that rolls: the newest words stay in view and older ones leave at the left edge.
/// The words come from a `StreamFlow` on the reply's text part, so they follow what the voice has said (or come in quickly when nothing is said),
/// and what they have shown is reported to the chat, so a panel opened meanwhile carries on from the same word. The measuring copy lays out the whole reply, so the pill is as wide as it will get and never resizes per word.
private struct PillReplyText: View {
    let text: String
    let chat: ChatStore
    var sizing = false

    @State private var flow: StreamFlow?
    @State private var reveal = GlyphReveal()
    @State private var settled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shown: String { PillReply.plain(flow?.pieces.map(\.text).joined() ?? "") }

    var body: some View {
        if sizing {
            Text(PillReply.plain(text)).font(.rickStatus)
        } else {
            let line = TimelineView(.animation(minimumInterval: 1.0 / 60, paused: settled)) { context in
                Text(shown)
                    .font(.rickStatus)
                    .foregroundStyle(Color.rickTextPrimary)
                    .textRenderer(PillWordFade(reveal: reveal, frame: Int(context.date.timeIntervalSinceReferenceDate * 60), settled: settled, blur: reduceMotion ? 0 : RickMotion.wordFadeBlur))
                    .fixedSize()
            }
            ViewThatFits(in: .horizontal) {
                line
                line
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .clipped()
                    .mask(HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: RickSpacing.lg)
                        Color.black
                    })
            }
            .onAppear(perform: start)
            .onChange(of: shown) { _, new in
                reveal.grow(to: new.count, at: ProcessInfo.processInfo.systemUptime)
                settled = false
            }
            .task(id: shown) {
                try? await Task.sleep(for: .seconds(GlyphReveal.span))
                if !Task.isCancelled { settled = true }
            }
        }
    }

    private func start() {
        guard flow == nil else { return }
        guard let message = chat.latestAssistant,
              let index = message.reply.parts.firstIndex(where: { if case .text(let part) = $0 { !part.isEmpty } else { false } }) else {
            flow = StreamFlow(text: text, streaming: false)
            return
        }
        let (id, store) = (message.id, chat)
        let flow = StreamFlow(text: text, streaming: true, shown: store.shown(part: index, of: id) ?? "")
        flow.update(text, streaming: false, pace: { store.pace(part: index, of: id) }, reveal: { store.reveal($0, part: index, of: id) })
        self.flow = flow
    }
}

/// Draws a line of text as `reveal` says: each glyph fades and unblurs in its turn, like a streamed reply's words.
private struct PillWordFade: TextRenderer {
    let reveal: GlyphReveal
    /// Change every frame, and when the fade has ended, so each tick redraws.
    let frame: Int
    let settled: Bool
    /// What a word blurs from as it comes into focus. 0 under Reduce Motion, which leaves the fade alone.
    let blur: CGFloat

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard !settled, let origin = layout.first?.first?.characterIndices.min() else {
            for line in layout { context.draw(line) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        for line in layout {
            for run in line where !run.isEmpty {
                let characters = run.characterIndices
                func look(_ i: Int) -> GlyphReveal.Look { reveal.look(of: origin.distance(to: characters[min(i, characters.count - 1)]), line: 0, at: now) }
                var i = 0, current = look(0)
                while i < run.count {
                    var end = i + 1, next = current
                    while end < run.count {
                        next = look(end)
                        if next != current { break }
                        end += 1
                    }
                    draw(run[i..<end], current, in: &context)
                    (i, current) = (end, next)
                }
            }
        }
    }

    private func draw(_ glyphs: Text.Layout.RunSlice, _ look: GlyphReveal.Look, in context: inout GraphicsContext) {
        guard look.progress < 1 else { return context.draw(glyphs) }
        guard look.progress > 0 else { return }
        var faded = context
        faded.opacity = look.progress
        let radius = look.sharp ? 0 : blur * (1 - look.progress)
        if radius > 0 {
            faded.clip(to: Path(glyphs.typographicBounds.rect.insetBy(dx: -2 * radius, dy: -2 * radius)))
            faded.addFilter(.blur(radius: radius))
        }
        faded.draw(glyphs)
    }
}
