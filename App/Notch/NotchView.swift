import SwiftUI

struct NotchView: View {
    @Bindable var vm: NotchViewModel
    var core: RickCore?
    var chat: ChatStore?
    var voice: VoiceController?
    var pushToTalk: PushToTalkMonitor?
    @State private var historyUI = HistoryUIState()
    @State private var settingsDraft = SettingsDraft()
    @State private var latestTick = 0
    @State private var hovering = false
    @State private var pillHovered = false
    @State private var badgeSeen = 0
    @State private var dropper = ComposerDetach()
    @State private var closedPill = ClosedPill()
    @State private var routinesKeep = ModelKeep<RoutinesModel>()
    /// A drag is over the notch or its composer; either lights the notch's outline.
    @State private var dragOver: Set<DropSpot> = []
    private enum DropSpot { case notch, composer }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var homeUI: HomeUIState { vm.home }
    private var workingStatus: WorkingStatus? { chat?.foregroundStatus }
    private var keys: NotchKeys { NotchKeys(core: core, chat: chat, voice: voice) }
    /// Dictation started on this display.
    private var voiceHere: Bool { keys.voiceHere(on: vm) }
    private var size: CGSize { vm.state == .open ? vm.currentOpenContentSize : vm.restingSize }
    /// The surface opens and resizes on the morph spring and closes on the quicker dismiss, so the big shape never bounces shut.
    private var sizeMotion: RickMotion.Role { isOpen ? .morph : .dismiss }
    /// Content always lays out at the open size; only the clip around it animates.
    private var layoutSize: CGSize { vm.currentOpenContentSize }
    private var handleShown: Bool { vm.state == .closed && vm.isCompactResting }
    private var corners: (top: CGFloat, bottom: CGFloat) {
        vm.state == .open ? NotchMetrics.cornerOpen : NotchMetrics.cornerClosed
    }
    /// Closed-notch hover grows the shape by `hoverLift` points, and a pill starting out of it by `bud` more; the open panel never scales.
    private var liftScale: CGFloat {
        let lift = (hovering ? NotchMetrics.hoverLift : 0) + (dropper.budding ? RickMotion.Dictation.bud : 0)
        return reduceMotion || vm.state == .open || handleShown || lift == 0 || size.width <= 0 ? 1 : 1 + lift / size.width
    }
    /// Inside the open body, whose top corners flare out by `cornerOpen.top` on each side.
    /// Open, it follows the tab on show; closed, the drop is sized from the live chat, the only tab with a composer, whichever tab the panel last showed.
    private var trayWidth: CGFloat { PillFit.maxWidth(layoutWidth: vm.openContentSize(for: isOpen ? vm.selectedTab : .chats, chats: isOpen ? nil : .live).width) }
    private var cardRunner: CardRunner? {
        guard let chat else { return nil }
        return { await chat.runCard($0, $1) }
    }
    private var awaitingApproval: Bool { core?.approvals.current != nil }
    private var awaitingAnswer: Bool { core?.backgroundTasks.activeQuestion != nil }
    private var awaitingMeetingAnswer: Bool { core?.meetings?.prompt != nil }
    private var awaitingSuggestion: Bool { core?.proactive.current != nil }
    /// A request, a task's question, an offer to record or a suggestion is waiting that no floating pill shows (dictation holding the pill, or a panel open on another display): the notch pulses and shows a badge.
    private func needsAttention(floating: PillState?) -> Bool {
        vm.state == .closed && (awaitingApproval || awaitingAnswer || (awaitingMeetingAnswer || awaitingSuggestion) && floating == nil) && floating?.isCard != true
    }
    /// The compact pill under a closed notch; the card only once it was opened, and only in the open panel.
    private var suggestionOffer: PillState.Offer? {
        guard awaitingSuggestion else { return nil }
        return isOpen ? core?.proactive.isExpanded == true ? .card : nil : .compact
    }
    private var isOpen: Bool { vm.state == .open }
    /// A run is going: a drag passing over does not open the notch.
    private var runBusy: Bool { chat?.phase == .responding }
    /// The notch has a run or a pill to show, so the pointer opens it to peek at the live chat, without the keyboard, and not for use.
    private var peeking: Bool { runBusy || closedPill.target != nil }
    /// What Rick is saying aloud is a finished reply that fits the pill: its text. Rick's own panel opening for the answer keeps today's Done.
    private var glanceReply: String? {
        guard !isOpen, vm.isSpeaking, chat?.phase == .idle, chat?.endedWithAnswer == true, chat?.replyPace() != nil, chat?.answerOpensNotch != true,
              let reply = chat?.latestAssistant?.reply, case .reply(let text)? = PillReply.state(for: reply, maxWidth: trayWidth) else { return nil }
        return text
    }
    /// What a reply that ends cleanly holds in the pill, or nil for Done. A run that used the computer says how it ended, Done or why it could not finish, in place of its reply.
    private var finishedReply: PillState? {
        guard chat?.answerOpensNotch != true, let reply = chat?.latestAssistant?.reply else { return nil }
        switch chat?.computerOutcome {
        case (.done, _)?: return nil
        case (.couldNot, let reason)?: return .couldNot(PillState.failureCause(reason))
        default: return PillReply.state(for: reply, maxWidth: trayWidth)
        }
    }
    /// The finished-task chip is out under the closed notch now, as opposed to merely owed while an approval, question, voice or reply holds the pill.
    private var taskDoneShown: Bool { !isOpen && closedPill.target == .taskDone }
    /// The one pill's state, from voice, approvals, scroll and the running reply; see `PillState.resolve`. A closed notch has no tab or scroll position.
    private var pill: PillState {
        PillState.resolve(.init(voice: voicePhase, clickDictation: voice?.source == .click,
                                approval: awaitingApproval, countdown: core?.cancelWindow.current != nil, question: awaitingAnswer, paused: chat?.handHeld ?? false, remote: core?.phone?.driving ?? false, taskDone: !isOpen && (core?.backgroundTasks.unseenFinished ?? 0) > 0, tab: isOpen ? vm.selectedTab : .chats, scrolledUp: isOpen && homeUI.scrolledUp,
                                status: workingStatus, responding: chat?.phase == .responding,
                                failed: !isOpen && chat?.showsFailure == true, speaking: vm.isSpeaking, open: isOpen, glance: glanceReply,
                                meeting: core?.meetings?.pill(closed: !isOpen), suggestion: suggestionOffer, offline: !isOpen && core?.modelOffline == true,
                                access: isOpen ? nil : AccessWatch.shared.need(talkKey: core?.voiceEnabled == true, latest: chat?.messages.last?.reply.parts)))
    }
    /// Dictation that starts while a pill is out takes that pill over at once, so it never goes home and comes back when audio arrives.
    private var voicePhase: VoiceController.Phase {
        guard voiceHere, let voice else { return .idle }
        return voice.phase == .preparing && closedPill.target != nil ? .listening : voice.pillPhase
    }
    /// What the pill, the floating spot and the badge show, resolved once per body: each read of `pill` could measure the reply again.
    private struct Resolved {
        let pill: PillState
        let floating: PillState?
        /// What the user sees and hears about: the open slot's pill, or the one floating under a closed notch.
        let spoken: PillState
        /// One pill view for the open slot and the floating spot, so opening with the pill out moves it instead of swapping it.
        let composerShown: Bool
        let needsAttention: Bool
    }
    private var resolved: Resolved {
        let pill = pill
        let floating = ClosedPill.floating(pill, closed: !isOpen, voiceHere: voiceHere, otherOpen: vm.otherPanelOpen)
        return Resolved(pill: pill, floating: floating, spoken: isOpen ? pill : closedPill.target ?? .hidden,
                        composerShown: isOpen ? pill != .hidden && !vm.isOnboarding : dropper.visible, needsAttention: needsAttention(floating: floating))
    }
    /// Between the notch's bottom edge and the pill.
    private var composerGap: CGFloat { isOpen ? NotchMetrics.trayGap : NotchMetrics.dropGap }
    /// A tap on the status opens the panel, except dictation and the approval card.
    private var tapOpens: Bool { !isOpen && !closedPill.shown.isCard && !closedPill.shown.isVoice }

    var body: some View {
        let now = resolved
        ZStack(alignment: .top) {
            ZStack(alignment: .top) {
                if vm.attachCard.isOpen {
                    Rectangle().hitSurface()
                        .frame(width: layoutSize.width, height: size.height + NotchMetrics.trayGap + vm.trayHeight)
                        .onTapGesture { vm.attachCard.close() }
                }
                if let chat, now.composerShown {
                    NotchComposer(chat: chat, voice: voice, pushToTalk: pushToTalk, speechLevel: vm.speechLevel, state: isOpen ? now.pill : closedPill.shown, width: trayWidth,
                                  drop: isOpen ? 1 : dropper.progress, dropContent: isOpen ? 1 : dropper.content, speaking: vm.isSpeaking, dwell: isOpen ? nil : closedPill,
                                  detached: !isOpen, notch: size, canFocus: !vm.isAutoOpened, card: vm.attachCard,
                                  stoppable: stoppable, onStop: stop,
                                  attachRoom: vm.attachRoom(composerTop: size.height + composerGap, composerWidth: trayWidth),
                                  onOpen: tapOpens ? { openPanel(card: closedPill.shown == .suggestion) } : nil,
                                  onBackToLatest: { vm.select(.chats); homeUI.followLatest(); latestTick += 1 }, onTrayHeight: { vm.noteTrayHeight($0) },
                                  onHeight: { vm.noteComposerHeight($0) },
                                  onMentionOpen: { vm.setMentionOpen($0) })
                    .offset(y: size.height + composerGap)
                    .onHover { if !isOpen { pillHovered = $0 } }
                    .onAppear { dropper.arrive() }
                    .dropDestination(for: DropIntake.Item.self, action: { items, _ in drop(items) }, isTargeted: { dragTargeted($0, .composer) })
                    .rickAnimation(sizeMotion, value: size.height + composerGap)
                    .transition(reduceMotion ? .opacity : isOpen ? .offset(y: -18).combined(with: .opacity) : .identity)
                }
            }
            .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
            .rickAnimation(RickMotion.content, value: now.pill == .hidden)
            // The click-away layer under the tray must draw above the body to catch taps on it. At rest the tray stays behind, where the drop tucks into the notch.
            .zIndex(vm.attachCard.isMounted ? 1 : 0)
            attentionBadge(now.needsAttention)
            // Surface and content are independent layers in a fixed, top-centered
            // canvas. Resizing the surface must never reposition the transcript.
            ZStack(alignment: .top) {
                NotchSurface(isExpanded: vm.state == .open,
                             topCornerRadius: corners.top, bottomCornerRadius: corners.bottom,
                             cameraHeight: vm.closedNotchSize.height)
                    .opacity(handleShown ? 0 : 1)
                    .frame(width: size.width, height: size.height)
                    .background(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom).hitSurface())
                    .clipShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
                    .overlay {
                        if handleShown { compactHandle(needsAttention: now.needsAttention).transition(.opacity) }
                    }
                    .overlay {
                        if !dragOver.isEmpty {
                            NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom)
                                .stroke(Color.rickAccent, lineWidth: 2)
                                .transition(.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                    .scaleEffect(liftScale, anchor: .top)
                    .contentShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
                    .onHover { value in
                        // Open, the pointer crossing the tabs and rows above this layer toggles it on every move, and each toggle would rebuild the whole panel; `vm.state` resyncs it on close.
                        guard !isOpen else { return }
                        hovering = value
                        if value, !voiceHere, core?.settingsFile.value.notchHoverOpens ?? true {
                            vm.hoverEntered(delay: vm.isCompactResting ? RickTiming.hoverOpenCompact : RickTiming.hoverOpen, peek: { peeking }, isStillHovering: { hovering })
                        } else { vm.hoverExited() }
                    }
                    .onTapGesture { if vm.state == .closed { vm.open() } }
                    .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
                    .rickAnimation(sizeMotion, value: size)
                    .rickAnimation(RickMotion.micro, value: hovering)
                    .rickAnimation(RickMotion.micro, value: dragOver.isEmpty)

                VStack(spacing: 0) {
                    Group {
                        if vm.isOnboarding { NotchOnboardingHeader(vm: vm, skip: { vm.finishOnboarding(core: core) }) } else { header }
                    }
                    .frame(height: vm.closedNotchSize.height)
                    ZStack(alignment: .top) {
                        if vm.isOnboarding {
                            panelBody(size: layoutSize) { onboardingContent }
                        } else {
                            // Chats stays mounted, at its own size, so coming back to it neither rebuilds the conversation nor springs the panel.
                            panelBody(size: vm.openContentSize(for: .chats)) { chatsContent }
                                .rickKept(shown: vm.selectedTab == .chats, slide: -RickMotion.swapSlide)
                            if vm.selectedTab != .chats {
                                panelBody(size: layoutSize) { otherContent }
                                    .rickSwap(vm.selectedTab, forward: vm.tabForward)
                            }
                        }
                    }
                    .frame(width: vm.windowSize.width,
                           height: max(0, vm.windowSize.height - vm.closedNotchSize.height), alignment: .top)
                }
                .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
                .opacity(vm.state == .open ? 1 : 0)
                .environment(\.rickContentHidden, vm.state != .open)
                .rickAnimation(RickMotion.content, value: vm.state)
                .mask {
                    revealShape
                        .rickAnimation(sizeMotion, value: size)
                }
                .allowsHitTesting(vm.state == .open)
                .accessibilityHidden(true, isEnabled: vm.state != .open)
            }
            .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
            .contentShape(revealShape)
            .dropDestination(for: DropIntake.Item.self, action: { items, _ in drop(items) }, isTargeted: { dragTargeted($0, .notch) })
        }
        .preferredColorScheme(.dark)
        .environment(\.appearsActive, true)
        .transaction { if reduceMotion { $0.animation = nil } }
        .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
        .animation(nil, value: vm.windowSize)
        .onExitCommand { escape() }
        .onAppear {
            historyUI.showMemory = { [vm] in vm.memoryRequested = true; vm.select(.routines) }
            vm.bindKeys(keys)
        }
        .onChange(of: now.floating, initial: true) { _, floating in
            closedPill.follow(floating, finishedCleanly: !isOpen && chat?.endedCleanly == true, atLimit: !isOpen && chat?.endedAtLimit == true, atBudget: chat?.endedAtBudget == true, answer: finishedReply)
        }
        .onChange(of: hovering || pillHovered, initial: true) { _, over in closedPill.pointerOver = over }
        .onChange(of: now.composerShown) { pillHovered = false; dragOver.remove(.composer) }
        .onChange(of: closedPill.target, initial: true) { _, target in
            if !isOpen { dropper.go(target != nil, reduceMotion: reduceMotion) }
        }
        .onChange(of: dropper.visible, initial: true) { _, out in vm.setPillOut(out) }
        .onChange(of: vm.state) { _, state in
            pillHovered = false
            if state == .open {
                closedPill.follow(nil, finishedCleanly: false)
                dropper.reset()
                AppCatalog.shared.refresh()
                if awaitingApproval || awaitingAnswer || core?.proactive.isExpanded == true { vm.select(.chats) }
                core?.backgroundTasks.markSeen()
            } else {
                hovering = vm.pointerOverClosedNotch
                core?.proactive.collapse()
                // A peek that closes mid-run leaves its pill where the panel held it, instead of dropping it from the notch again.
                if let floating = now.floating { closedPill.follow(floating, finishedCleanly: false); dropper.rest() }
            }
            core?.proactive.tick()
        }
        .onChange(of: chat?.runID) { if isOpen, !vm.isOnboarding { closeForSend() } }
        .onChange(of: core?.approvals.current?.id) { _, id in
            if id != nil, vm.state == .open { vm.select(.chats) }
        }
        .onChange(of: now.pill) { _, pill in
            if pill != .composer { vm.attachCard.close() }
        }
        .onChange(of: now.spoken.spoken()) { announce(now.spoken) }
        .onChange(of: now.pill.isCard, initial: true) { _, card in vm.showsCard = card }
        .onChange(of: core?.backgroundTasks.activeQuestion?.id) { _, id in
            if id != nil, vm.state == .open { vm.select(.chats) }
        }
        .task(id: taskDoneShown ? core?.backgroundTasks.unseenFinished ?? 0 : 0) {
            guard taskDoneShown else { return }
            try? await Task.sleep(for: .seconds(RickTiming.taskDoneHold))
            if !Task.isCancelled { core?.backgroundTasks.markSeen() }
        }
        .onChange(of: vm.chatsMode) { _, mode in
            if mode == .list { homeUI.followLatest(); chat?.errorText = nil }
        }
        // After the close animation, so the transcript does not relayout while it fades.
        .onChange(of: vm.isTransitioning) { _, transitioning in
            if !transitioning, vm.state == .closed { homeUI.followLatest(); vm.releaseHover() }
        }
        .onChange(of: vm.state == .open, initial: true) { _, open in
            if open { core?.refreshModelStatus() }
        }
    }

    /// The body and the composer take drops alike: the panel opens on the live chat and the files go to the draft.
    private func drop(_ items: [DropIntake.Item]) -> Bool {
        dragOver = []
        guard let chat, !items.isEmpty else { return false }
        vm.open(on: .chats)
        chat.attach(items: items)
        return true
    }

    private func dragTargeted(_ on: Bool, _ spot: DropSpot) {
        if on { dragOver.insert(spot); dragEntered() } else { dragOver.remove(spot) }
    }

    private func dragEntered() {
        if vm.state == .closed, !runBusy { vm.open(on: .chats) }
    }

    private var stoppable: Bool { keys.stoppable(on: vm) }
    private func stop() { keys.stop() }

    /// Said once as a state begins. A new tool inside `working` keeps its name, so it stays silent, and an approval announces itself.
    private func announce(_ state: PillState) {
        let detail = state == .working ? workingStatus?.title : state == .notice ? voice?.notice : state == .suggestion ? core?.proactive.current?.title : nil
        // Speech is already audible, and VoiceOver would talk over it.
        if state != .speaking, !(state.isAnswer && vm.isSpeaking), let text = state.spoken(detail: detail) { AccessibilityNotification.Announcement(text).post() }
    }

        /// A run started with the notch open: the pill rides from the composer's slot to the floating spot while the panel closes. It starts at rest so it never retracts into the notch first.
    private func escape() { keys.escape(on: vm) }

    private func closeForSend() {
        if let pill = ClosedPill.floating(pill, closed: true, voiceHere: voiceHere, otherOpen: vm.otherPanelOpen) {
            closedPill.follow(pill, finishedCleanly: false)
            dropper.rest()
        }
        vm.close(forSend: true)
    }

    private func switchChat(to id: String) {
        chat?.continueConversation(segmentID: id)
        vm.select(.chats)
    }

    /// ⌘N: the Chats list with the new side chat's name field open.
    private func newSideChat() {
        guard chat?.phase == .idle else { return }
        historyUI.newSideChatRequested = true
        vm.select(.chats, landing: .list)
    }

    /// The wrapper stays so the insertion has a stable parent to animate under.
    private func attentionBadge(_ needsAttention: Bool) -> some View {
        ZStack {
            if needsAttention { badgeButton.transition(reduceMotion ? .opacity : .scale(scale: 0.4, anchor: .top).combined(with: .opacity)) }
        }
        .rickAnimation(.budOut, value: needsAttention)
    }

    /// A tap on the pill, the badge or the handle. A suggestion's own tap opens its card; the rest open the panel as it was.
    private func openPanel(card: Bool) {
        guard card, let proactive = core?.proactive, proactive.current != nil else { vm.open(); return }
        proactive.expand()
        vm.open(on: .chats)
    }

    private var attentionLabel: String {
        if awaitingApproval { return String(localized: "Rick needs your approval") }
        if awaitingAnswer { return String(localized: "Rick has a question") }
        if awaitingMeetingAnswer { return String(localized: "Rick asks about a meeting") }
        return String(localized: "Rick has a suggestion")
    }

    private var badgeButton: some View {
        Button { openPanel(card: !awaitingApproval && !awaitingAnswer && !awaitingMeetingAnswer) } label: {
            HStack(spacing: RickSpacing.xxs) {
                Image(systemName: awaitingApproval || awaitingAnswer || awaitingMeetingAnswer || !awaitingSuggestion ? "hand.raised.fill" : "sparkles")
                    .symbolEffect(.pulse, options: .repeat(3), value: reduceMotion ? 0 : badgeSeen)
                    .onAppear { badgeSeen += 1 }
                if let count = core?.approvals.queue.count, count > 1 { Text("\(count)").monospacedDigit() }
            }
            .font(.rickFootnote.weight(.bold))
            .foregroundStyle(Color.rickOnAccent)
            .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.xxs)
            .background(Capsule().fill(Color.rickAccent))
            .contentShape(Capsule())
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .offset(y: size.height + RickSpacing.xs)
        .accessibilityLabel(attentionLabel)
        .accessibilityHint("Opens Rick")
    }

    private func compactHandle(needsAttention: Bool) -> some View {
        Button { openPanel(card: !awaitingApproval && !awaitingAnswer && !awaitingMeetingAnswer) } label: {
            Capsule()
                .fill(needsAttention ? Color.rickAccent : voiceHere ? Color.rickAccent : hovering ? Color.rickTextPrimary : Color.rickTextSecondary)
                .frame(width: RickSize.handle.width, height: RickSize.handle.height)
                .frame(width: size.width, height: size.height)
                .background(Capsule().hitSurface())
                .glassEffect(.regular, in: .capsule)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Open Rick")
        .accessibilityLabel("Open Rick")
    }

    private var revealShape: NotchRevealShape {
        NotchRevealShape(size: size, topCornerRadius: corners.top, bottomCornerRadius: corners.bottom)
    }

    private var header: some View {
        RickTabs(NotchViewModel.Tab.allCases.map { RickTabItem($0, $0.label, systemImage: $0.symbol) },
                 selection: Binding(get: { vm.selectedTab }, set: { if $0 != vm.selectedTab || $0 == .chats { vm.select($0, landing: .list) } }),
                 style: .header, gapAfter: .routines, gapWidth: vm.closedNotchSize.width + NotchMetrics.headerCameraReserve)
            .frame(width: max(0, layoutSize.width - 2 * NotchMetrics.bodyInset))
            .padding(.top, RickSpacing.hair)
            .background { tabShortcuts }
    }

    /// ⌘1 to ⌘4 in tab order, and ⌘N for a new side chat. A person arriving on Chats this way lands on its list, as with a click.
    private var tabShortcuts: some View {
        Group {
            ForEach(NotchViewModel.Tab.allCases) { tab in
                Button(tab.label) { vm.select(tab, landing: .list) }
                    .keyboardShortcut(KeyEquivalent(Character("\(tab.index + 1)")), modifiers: .command)
            }
            Button("New side chat", action: newSideChat).keyboardShortcut("n", modifiers: .command)
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
    /// Shown until Rick has started. A start that failed leaves nothing to wait for, so a slow one says so instead of spinning on.
    private var starting: some View {
        RickLoading(slow: String(localized: "Rick is still starting. If this stays, quit Rick and open it again."), action: "Quit Rick") { NSApp.terminate(nil) }
    }

    @ViewBuilder private var onboardingContent: some View {
        if let core, let chat { OnboardingView(core: core, chat: chat, step: $vm.onboardingStep, finish: { vm.finishOnboarding(core: core) }) } else { starting }
    }
    private func panelBody<Body: View>(size: CGSize, @ViewBuilder _ body: () -> Body) -> some View {
        body()
            .environment(\.attachmentStore, chat?.sessions.attachments)
            .environment(\.cardSources, core?.cardSources)
            .environment(\.phoneTasks, core?.phone)
            .environment(\.cardRunner, cardRunner)
            .environment(\.memoryStore, core?.toolSystem.memory)
            .environment(\.historyUI, historyUI)
            .environment(\.notchHost, vm)
            .environment(\.replyPaceSource, chat)
            .buttonStyle(.rick())
            .padding(.horizontal, NotchMetrics.bodyInset).padding(.top, RickSpacing.sm).padding(.bottom, RickSpacing.lg)
            .frame(width: size.width, height: max(0, size.height - vm.closedNotchSize.height), alignment: .top)
    }

    @ViewBuilder private var chatsContent: some View {
        if let core, let chat {
            ChatsTabView(core: core, chat: chat, ui: historyUI, homeUI: homeUI, vm: vm, scrollToLatestTick: latestTick,
                         onDelete: { chat.conversationDeleted($0) }, onSwitch: switchChat)
        } else { starting }
    }

    @ViewBuilder private var otherContent: some View {
        if let core {
            switch vm.selectedTab {
            case .chats: EmptyView()
            case .routines:
                RoutinesTabView(core: core, keep: routinesKeep, routinesRequested: $vm.routinesRequested, memoryRequested: $vm.memoryRequested, taskFocus: $vm.taskFocus,
                                canResumeTask: chat?.canResumeTask ?? false, onResumeTask: { chat?.resumeTask($0); vm.select(.chats) })
            case .connections: ConnectionsTabView(core: core, draft: settingsDraft)
            case .settings: SettingsView(core: core, draft: settingsDraft)
            }
        } else { starting }
    }
}

/// What the panel's keys act on: Esc, and Stop. The model keeps one for keys the SwiftUI tree never receives, so it holds the app's objects and not the view, which holds the model.
@MainActor
struct NotchKeys {
    let core: RickCore?
    let chat: ChatStore?
    let voice: VoiceController?

    /// Dictation started on the display of `vm`.
    func voiceHere(on vm: NotchViewModel) -> Bool { voice.map { $0.isActive && $0.displayID == vm.displayID } ?? false }

    private var backgroundWork: Bool { core?.backgroundTasks.hasActive == true }
    func stoppable(on vm: NotchViewModel) -> Bool { chat?.canStop == true || vm.isSpeaking || backgroundWork }

    /// A run, or a reply still coming onto the screen, is interrupted, which cuts speech off too; other speech is cut off without touching the chat.
    /// With the chat quiet and only background work going, Stop ends all of it.
    func stop() {
        if chat?.canStop == true || chat?.isRevealing == true { chat?.stop() }
        else if backgroundWork { Task { await core?.stopEverything?() } }
        else { chat?.onInterrupt?() }
    }

    func escape(on vm: NotchViewModel) {
        if vm.attachCard.isOpen { vm.attachCard.close() }
        else if voiceHere(on: vm) { voice?.cancel() }
        else if vm.isOnboarding { vm.close() }
        else if vm.selectedTab == .chats, let approvals = core?.approvals, approvals.current != nil { approvals.decide(.deny) }
        else if let window = core?.cancelWindow, window.current != nil { window.cancel() }
        else if vm.selectedTab == .chats, core?.proactive.isExpanded == true { core?.proactive.collapse() }
        else if core?.approvals.current == nil, stoppable(on: vm) { stop() } else { vm.close() }
    }
}

extension NotchViewModel {
    /// Routes the panel's Esc to `keys`, holding this model weakly so the model and its view never keep each other alive.
    func bindKeys(_ keys: NotchKeys) {
        escape = { [weak self] in if let self { keys.escape(on: self) } }
    }
}
