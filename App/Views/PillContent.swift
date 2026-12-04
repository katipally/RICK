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
    /// The states that lead with Rick's mark, which one view draws across all of them so it morphs instead of coming and going.
    var isMarkLed: Bool {
        switch self {
        case .listening, .thinking, .working, .replying, .speaking, .reply, .replyReady, .cardReady, .done, .taskDone, .failure, .meetingProcessing: true
        default: false
        }
    }

    /// What keeps one content view alive across states: a flag or a reply's words changing is the same content.
    var contentIdentity: String {
        switch self {
        case .listening: "listening"
        case .latest: "latest"
        case .reply: "reply"
        default: "\(self)"
        }
    }

    /// Rick's mark for a state, wherever his status is drawn. Listening is `RickMark.listening`, and every state without a mark of its own rests.
    @MainActor func mark(speechLevel: @escaping () -> Float = { 0 }) -> RickMark {
        switch self {
        case .thinking, .working, .replying, .meetingProcessing: RickMark(state: .working)
        case .speaking: RickMark(live: { .speaking(level: speechLevel()) })
        case .done, .taskDone, .replyReady, .cardReady: RickMark(state: .complete)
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
    var onBackToLatest: () -> Void = {}
    private let activity = RickActivity.shared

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
    @State private var bands = LatestBands()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The mark sits outside the swapped content, so it stays mounted while the pill changes state and only the labels blur.
        ZStack(alignment: .leading) {
            content
                .id(state.contentIdentity)
                .transition(RickMotion.swap(reduceMotion: reduceMotion))
        }
        .rickAnimation(RickMotion.Role.morph, value: state.contentIdentity)
        .overlay(alignment: .leading) { persistentMark }
        // On the whole content, not each row: a row swapped out under the pointer, as clicking Stop does, never hears the pointer leave.
        .onHover { hovering = $0 }
        // The panel opening or closing moves the pill out from under a still pointer, which reports no exit either.
        .onChange(of: escStops) { hovering = false }
        .onChange(of: tool, initial: true) { _, new in if let new { status = new } }
        .onChange(of: voice?.notice, initial: true) { _, new in if let new { (notice, lastNoticeAction) = (new, voice?.noticeAction) } }
    }

    /// One mark for every mark-led state, laid over the clear slots the rows keep for it. Its frame and inset ride the morph when listening widens it.
    @ViewBuilder private var persistentMark: some View {
        if state.isMarkLed, !sizing {
            let listening: Bool = if case .listening = state { true } else { false }
            let mark: RickMark = switch state {
            case .listening: .listening(voice, bands: bands)
            case .reply where speaking: RickMark(live: { .speaking(level: speechLevel()) })
            default: state.mark(speechLevel: speechLevel)
            }
            let side = listening ? voiceMarkSide : markSide
            mark
                .frame(width: side * (listening ? RickSize.voiceMarkAspect : 1), height: side)
                .padding(.leading, listening ? RickSpacing.lg : capInset)
                .rickAnimation(RickMotion.Role.morph, value: listening)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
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
        case .countdown:
            row(stop: PillStop(help: "Cancel") { chat.core.cancelWindow.cancel() }) { countdownLabel }
        case .notice:
            row(action: noticeAction) { stateLabel("exclamationmark.circle", tint: .rickWarning) }
        // One branch, so the mark keeps its identity between the three and only the label changes.
        case .thinking, .working, .replying:
            let shared = chat.core.sharedContext?.label
            row(stop: stop, markLed: true, shared: shared) {
                HStack(spacing: RickSpacing.xs) {
                    statusLabel(spoken)
                    if shared != nil { SharedContextMark() }
                }
            }
        case .speaking:
            row(stop: stop ?? speakingStop, markLed: true, alone: true) { markSlot(side: markSide) }
        case .reply(let text):
            row(stop: speaking ? stop ?? speakingStop : stop, markLed: true) {
                HStack(spacing: markGap) {
                    markSlot(side: markSide)
                    PillReplyText(text: text, chat: chat, sizing: sizing).id(text)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .card(let id):
            PillCard(chat: chat, id: id, sizing: sizing)
                .frame(width: width)
        case .replyReady, .cardReady:
            row(markLed: true) {
                HStack(spacing: markGap) {
                    markSlot(side: markSide)
                    HStack(spacing: RickSpacing.xs) {
                        Text(spoken).font(.rickStatus).foregroundStyle(Color.rickTextPrimary)
                        if hint { Text("Hover the notch to read").font(.rickStatus).foregroundStyle(Color.rickTextSecondary) }
                    }
                }
            }
        case .latest(let responding):
            button("Latest", symbol: "arrow.down", stop: responding ? stop : nil, action: onBackToLatest)
        case .failure:
            failure
        case .done, .taskDone:
            row(markLed: true) { markLabel() }
        case .limited:
            row { stateLabel("exclamationmark.circle", tint: .rickTextSecondary) }
        case .budget:
            budget
        case .offline:
            row { stateLabel("wifi.slash", tint: .rickWarning) }
        case .access(let need):
            row(action: need.action) { stateLabel("exclamationmark.circle", tint: .rickWarning) }
        case .couldNot:
            row { stateLabel("exclamationmark.circle", tint: .rickWarning) }
        case .meetingPrompt:
            meetingPrompt
        case .paused:
            paused
        case .remote:
            row(stop: PillStop(help: "Take back control", esc: false) { chat.core.phone?.takeBack() }) { stateLabel("iphone", tint: .rickWarning) }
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
            if let pending = chat.core.approvals.current, let form = pending.form {
                PillForm(pending: pending, form: form, approvals: chat.core.approvals, sizing: sizing)
                    .frame(width: width)
                    .id(pending.id)
            } else if let pending = chat.core.approvals.current {
                PillApproval(pending: pending, approvals: chat.core.approvals, voice: chat.core.voiceApprovals, sizing: sizing)
                    .frame(width: width)
                    .id(pending.id)
            }
        }
    }

    /// What the notice offers; once the notice is gone, what the last one did, so a pill fading out keeps its button.
    private var noticeAction: NoticeAction? { voice?.notice == nil ? lastNoticeAction : voice?.noticeAction }

    /// The running tool's status, not Thinking or Replying, which have states of their own.
    private var tool: WorkingStatus? { chat.foregroundStatus.flatMap { $0 == .thinking || $0 == .replying ? nil : $0 } }
    private var working: WorkingStatus { tool ?? status }

    /// The live text of the states that carry one; see `PillState.spoken`.
    private var spoken: String {
        let detail = switch state {
        case .preparing: voice?.modelProgress.map { String(localized: "Preparing speech model \($0.formatted(.percent.precision(.fractionLength(0))))") }
        case .notice: voice?.notice ?? notice
        case .working: working.onMac ? chat.core.computerUse.line(after: working.title) : working.title
        case .failure: PillState.failureCause(chat.errorText)
        case .countdown: chat.core.cancelWindow.current.map { String(localized: "\($0.headline) in \(Duration.seconds($0.remaining(at: .now)).formatted(.units(allowed: [.seconds], width: .wide))), Cancel to stop it") }
        case .taskDone: chat.core.backgroundTasks.lastFinishedTitle.map { String(localized: "Task done: \($0)") }
        default: nil as String?
        }
        return state.spoken(detail: detail) ?? ""
    }

    /// Where a run in an app can be stopped without the pill: the shortcut works from anywhere.
    private var stopTip: String { (state == .working || state == .paused) && working.onMac ? chat.core.computerUse.hint ?? "" : "" }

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
    /// `shared` says what the turn handed the model from the screen; it joins the row's label and tooltip.
    private func row(stop: PillStop? = nil, action: NoticeAction? = nil, markLed: Bool = false, alone: Bool = false, shared: String? = nil, @ViewBuilder label: () -> some View) -> some View {
        let slot = shown(stop)
        return HStack(spacing: 0) {
            statusTap {
                label()
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel([action?.help ?? spoken, shared ?? ""].filter { !$0.isEmpty }.joined(separator: ". "))
                    .help([action?.help ?? stopTip, shared ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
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
                    .accessibilityHidden(true, isEnabled: !reserved)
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

    /// Budget reached and Continue, which allows one more turn's tokens and carries on.
    private var budget: some View {
        HStack(spacing: 0) {
            statusTap {
                stateLabel("gauge.with.needle", tint: .rickWarning)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spoken)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, RickSpacing.lg).padding(.trailing, RickSpacing.sm).padding(.vertical, RickSpacing.sm)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            if chat.endedAtBudget {
                Button("Continue") { chat.continueAfterBudget() }
                    .accessibilityHint("Lets this work use one more turn of tokens and carries on")
                    .buttonStyle(.rick(.ghost, size: .bare))
                    .font(.rickRow)
                    .foregroundStyle(Color.rickTextPrimary)
                    .fixedSize()
                    .padding(.leading, RickSpacing.sm).padding(.trailing, RickSpacing.lg).padding(.vertical, RickSpacing.md)
                    .contentShape(Capsule())
                    .pointerStyle(.link)
            }
        }
    }

    private var failure: some View {
        HStack(spacing: 0) {
            statusTap {
                markLabel()
                    .lineLimit(1)
                    .padding(.leading, capInset).padding(.trailing, RickSpacing.xs).padding(.vertical, RickSpacing.sm)
                    .contentShape(Rectangle())
            }
            .layoutPriority(1)
            if chat.canRetry && (chat.errorFailure?.actions.contains(.retry) ?? true) {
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

    private var heard: some View {
        markSlot(side: voiceMarkSide, aspect: RickSize.voiceMarkAspect)
    }

    /// The room for Rick's mark, `side` tall and `aspect` times as wide; `persistentMark` draws into it.
    private func markSlot(side: CGFloat, aspect: CGFloat = 1) -> some View {
        Color.clear.frame(width: side * aspect, height: side)
    }

    private func markLabel() -> some View {
        HStack(spacing: markGap) {
            markSlot(side: markSide)
            Text(spoken).font(.rickStatus).foregroundStyle(Color.rickTextPrimary)
        }
    }

    /// The icon carries the state's color; the text stays primary, since a tinted label cannot reach contrast over a bright backdrop.
    private func stateLabel(_ symbol: String, tint: Color) -> some View {
        Label { Text(spoken).foregroundStyle(Color.rickTextPrimary) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
            .font(.rickStatus)
    }

    /// The seconds first, so a long action never pushes them out of a narrow pill.
    @ViewBuilder private var countdownLabel: some View {
        if activity.dormant {
            countdownRow(at: .now)
        } else {
            TimelineView(.periodic(from: .now, by: 0.25)) { countdownRow(at: $0.date) }
        }
    }

    private func countdownRow(at date: Date) -> some View {
        let pending = chat.core.cancelWindow.current
        return HStack(spacing: RickSpacing.xs) {
            Text(Duration.seconds(pending?.remaining(at: date) ?? 0), format: .units(allowed: [.seconds], width: .narrow)).monospacedDigit().foregroundStyle(Color.rickAccent)
            Text(pending?.headline ?? "").lineLimit(1).truncationMode(.tail).foregroundStyle(Color.rickTextPrimary)
        }
        .font(.rickStatus)
    }

    private func statusLabel(_ title: String) -> some View {
        HStack(spacing: markGap) {
            markSlot(side: markSide)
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
    @State private var choosingScope = false

    private var request: ApprovalRequest { pending.request }
    /// A computer-use request names its app the way the model did, often by bundle id; the card says what Finder calls it. Other tools show their exact text.
    private func shown(_ text: String) -> String { request.tool == "computer" ? WorkingStatus.namingApps(in: text) : text }
    private var headline: String { shown(request.headline) }
    private var detailText: String { shown(request.detail) }
    private var isHigh: Bool { request.risk.isHighStakes }
    private var looksHigh: Bool { request.badge.isHighStakes }
    private var tint: Color { looksHigh ? .rickWarning : .rickAccent }
    private var toolName: String { InboxText.toolTitle(request.tool) }
    private var total: Int { approvals.queue.count }

    private var spokenSummary: String {
        var parts = [looksHigh ? String(localized: "High risk approval needed.") : String(localized: "Approval needed.")]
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
            if request.isGrantable {
                ForEach(scopeChoices, id: \.title) { choice in
                    Button("Allow for \(choice.title)") { if approvals.isArmed { approvals.decide(choice.decision, for: pending.id) } }
                }
            }
        }
        .onChange(of: pending.id) { choosingScope = false }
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
            if looksHigh {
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
        Button(request.tool == Approver.passTool ? "Not now" : "Deny") { approvals.decide(.deny, for: pending.id) }
            .buttonStyle(.rick())
            .keyboardShortcut(sizing ? nil : KeyboardShortcut.cancelAction)
            .accessibilityHint("Declines this action. Shortcut: Escape")
    }

    private var scopeChoices: [(title: String, decision: ApprovalDecision)] {
        var choices: [(title: String, decision: ApprovalDecision)] = []
        if (request.parentTaskID ?? request.taskID) != nil { choices.append((String(localized: "This task"), .allowTask)) }
        if request.routineID != nil { choices.append((String(localized: "This routine"), .allowRoutine)) }
        choices.append((String(localized: "1 hour"), .allowHour))
        return choices
    }

    /// Allow now and keep allowing this action for a while. Allow beside it stays once.
    /// Plain buttons that swap in place, since a menu does not take a click on a panel that never becomes key.
    @ViewBuilder private var scopes: some View {
        if choosingScope {
            Button("Back") { choosingScope = false }.buttonStyle(.rick())
            ForEach(scopeChoices, id: \.title) { choice in
                Button(choice.title) { approvals.decide(choice.decision, for: pending.id) }
                    .buttonStyle(.rick())
                    .accessibilityLabel("Allow for \(choice.title)")
            }
        } else {
            Button("Allow for…") { choosingScope = true }
                .buttonStyle(.rick())
                .accessibilityHint("Allows now and keeps allowing this action for the task, the routine or an hour")
        }
    }

    /// Return is only ever a shortcut on the key panel, so it never reaches another app. A held key must not allow the request that follows the one it answered.
    static func isHeldKey(_ event: NSEvent?) -> Bool { event.map { $0.type == .keyDown && $0.isARepeat } ?? false }

    private var allow: some View {
        HStack(spacing: RickSpacing.sm) {
            if request.isGrantable { scopes }
            if !choosingScope {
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
        }
        .disabled(!approvals.isArmed)
        .help(approvals.isArmed ? "" : String(localized: "Allow unlocks in a moment"))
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
            RickTextField("Your answer", text: $reply, onSubmit: send)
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
    private let activity = RickActivity.shared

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
                .accessibilityHidden(true, isEnabled: current == nil)
            }
        }
        .onChange(of: current, initial: true) { _, new in if let new { kept = new } }
    }

    @ViewBuilder private func waiting(until: Date?) -> some View {
        if sizing || until == nil { Text("Waiting for your voice 25 s").monospacedDigit().opacity(until == nil ? 0 : 1) }
        else if let until {
            if activity.dormant {
                Text("Waiting for your voice \(max(Int(until.timeIntervalSinceNow.rounded(.up)), 0)) s").monospacedDigit()
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Waiting for your voice \(max(Int(until.timeIntervalSince(context.date).rounded(.up)), 0)) s").monospacedDigit()
                }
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
    private let activity = RickActivity.shared

    /// Stored, not derived from the flow, so a frame of the line never rebuilds the plain text.
    @State private var shown = ""

    var body: some View {
        if sizing {
            Text(PillReply.plain(text)).font(.rickStatus)
        } else {
            // One clock above both candidates, so the line that does not fit never runs a clock of its own.
            TimelineView(.animation(minimumInterval: activity.frameInterval, paused: settled || activity.dormant)) { context in
                let line = Text(shown)
                    .font(.rickStatus)
                    .foregroundStyle(Color.rickTextPrimary)
                    .textRenderer(PillWordFade(reveal: reveal, frame: Int(context.date.timeIntervalSinceReferenceDate / activity.frameInterval), settled: settled, blur: reduceMotion || activity.throttled ? 0 : RickMotion.wordFadeBlur))
                    .fixedSize()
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
            }
            .onAppear(perform: start)
            .onChange(of: flow?.pieces, initial: true) { _, pieces in shown = PillReply.plain(pieces?.map(\.text).joined() ?? "") }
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

/// A form an outside server asked for, in the pill. Its text is shown as that server's, in a well, under a header that names it, and never as Rick's.
/// The text scrolls inside whatever height the canvas leaves, so Decline and Send stay on screen. Closing it with Escape declines; Cancel dismisses it without choosing.
struct PillForm: View {
    let pending: InlineApprovalPresenter.Pending
    let form: FormPrompt
    let approvals: InlineApprovalPresenter
    var sizing = false

    @State private var values: [String: String] = [:]
    @State private var problem: String?
    @State private var bodyHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if sizing {
                content
            } else {
                ScrollView { content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 } }
                    .frame(maxHeight: bodyHeight)
                    .scrollBounceBehavior(.basedOnSize)
            }
            if let problem { Text(problem).font(.rickCaption).foregroundStyle(Color.rickWarning).frame(maxWidth: .infinity, alignment: .leading) }
            buttons
        }
        .padding(RickSpacing.md)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("The server \(form.source) is asking for information. \(form.message)")
        .onAppear {
            guard !sizing else { return }
            for field in form.fields where values[field.id] == nil { values[field.id] = field.initial }
            AccessibilityNotification.Announcement(String(localized: "The server \(form.source) is asking you for information")).post()
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(spacing: RickSpacing.xs) {
                Image(systemName: "text.bubble.fill").foregroundStyle(Color.rickAccent)
                Text("Asked by the server \(form.source)").font(.rickRow)
            }
            Text("This text comes from that server, not from Rick.").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !form.message.isEmpty {
                Text(form.message).font(.rickBody).foregroundStyle(Color.rickTextPrimary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(RickSpacing.sm)
                    .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
            }
            ForEach(form.fields) { field in fieldRow(field) }
        }
    }

    private func binding(_ field: FormPrompt.Field) -> Binding<String> {
        Binding(get: { values[field.id] ?? (sizing ? field.initial : "") }, set: { values[field.id] = $0; problem = nil })
    }

    @ViewBuilder private func fieldRow(_ field: FormPrompt.Field) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text(field.required ? "\(field.title) (required)" : field.title).font(.rickCaption).foregroundStyle(Color.rickTextPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !field.detail.isEmpty { Text(field.detail).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).frame(maxWidth: .infinity, alignment: .leading) }
            switch field.kind {
            case .text, .number:
                RickTextField(LocalizedStringResource(stringLiteral: field.title), text: binding(field)).controlSize(.small)
            case .toggle:
                Toggle(field.title, isOn: Binding(get: { binding(field).wrappedValue == "true" }, set: { binding(field).wrappedValue = String($0) }))
                    .labelsHidden().controlSize(.small)
            case .choice(let choices):
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.xs) { options(field, choices) }
                    VStack(alignment: .leading, spacing: RickSpacing.xs) { options(field, choices) }
                }
                .controlSize(.small)
            }
        }
    }

    private func options(_ field: FormPrompt.Field, _ choices: [FormPrompt.Choice]) -> some View {
        ForEach(choices, id: \.value) { choice in
            Button(choice.title) { binding(field).wrappedValue = choice.value }
                .buttonStyle(.rick(binding(field).wrappedValue == choice.value ? .primary : .secondary))
                .accessibilityAddTraits(binding(field).wrappedValue == choice.value ? .isSelected : [])
        }
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) { decline; cancel; Spacer(minLength: 0); send }
            VStack(alignment: .trailing, spacing: RickSpacing.xs) { send; cancel; decline }
        }
        .controlSize(.small)
    }

    private var decline: some View {
        Button("Decline") { approvals.decide(.deny, for: pending.id) }
            .buttonStyle(.rick())
            .keyboardShortcut(sizing ? nil : KeyboardShortcut.cancelAction)
            .accessibilityHint("Tells the server you refuse. Shortcut: Escape")
    }

    private var cancel: some View {
        Button("Cancel") { approvals.cancelForm(for: pending.id) }
            .buttonStyle(.rick())
            .accessibilityHint("Dismisses the request without answering")
    }

    private var send: some View {
        Button("Send") { problem = approvals.submit(values, for: pending.id) }
            .buttonStyle(.rick(.primary))
            .keyboardShortcut(sizing ? nil : KeyboardShortcut.defaultAction)
            .accessibilityHint("Sends your answers to the server. Shortcut: Return")
    }
}
