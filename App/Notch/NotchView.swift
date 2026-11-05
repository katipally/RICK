import SwiftUI

struct NotchView: View {
    @Bindable var vm: NotchViewModel
    var core: RickCore?
    var chat: ChatStore?
    var voice: VoiceController?
    @State private var historyUI = HistoryUIState()
    @State private var homeUI = HomeUIState()
    @State private var settingsDraft = SettingsDraft()
    @State private var latestTick = 0
    @State private var hovering = false
    @State private var dropper = ComposerDetach()
    @State private var closedPill = ClosedPill()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    private var workingStatus: WorkingStatus? { chat?.foregroundStatus }
    /// Dictation started on this display.
    private var voiceHere: Bool { voice.map { $0.isActive && $0.displayID == vm.displayID } ?? false }
    private var size: CGSize { vm.state == .open ? vm.currentOpenContentSize : vm.restingSize }
    /// Content always lays out at the open size; only the clip around it animates.
    private var layoutSize: CGSize { vm.currentOpenContentSize }
    private var handleShown: Bool { vm.state == .closed && vm.isCompactResting }
    private var corners: (top: CGFloat, bottom: CGFloat) {
        vm.state == .open ? NotchMetrics.cornerOpen : NotchMetrics.cornerClosed
    }
    /// Closed-notch hover grows the shape by `hoverLift` points; the open panel never scales.
    private var liftScale: CGFloat {
        reduceMotion || vm.state == .open || handleShown || !hovering ? 1 : 1 + NotchMetrics.hoverLift / size.width
    }
    /// Inside the open body, whose top corners flare out by `cornerOpen.top` on each side.
    /// Open, it follows the tab on show; closed, the drop is sized from Home, the only tab with a composer, whichever tab the panel last showed.
    private var trayWidth: CGFloat { PillFit.maxWidth(layoutWidth: vm.openContentSize(for: isOpen ? vm.selectedTab : .home).width) }
    private var awaitingApproval: Bool { core?.approvals.current != nil }
    private var awaitingAnswer: Bool { core?.backgroundTasks.activeQuestion != nil }
    /// A request or a task's question is waiting that no floating pill shows (a compact handle, or dictation holding the pill): the notch pulses and shows a badge.
    private var needsAttention: Bool { vm.state == .closed && (awaitingApproval || awaitingAnswer) && floating?.isCard != true }
    private var isOpen: Bool { vm.state == .open }
    /// The finished-task chip is out under the closed notch now, as opposed to merely owed while an approval, question, voice or reply holds the pill.
    private var taskDoneShown: Bool { !isOpen && closedPill.target == .taskDone }
    /// The one pill's state, from voice, approvals, scroll and the running reply; see `PillState.resolve`. A closed notch has no tab or scroll position.
    private var pill: PillState {
        PillState.resolve(.init(voice: voiceHere ? voice?.phase ?? .idle : .idle, clickDictation: voice?.source == .click,
                                approval: awaitingApproval, question: awaitingAnswer, taskDone: !isOpen && (core?.backgroundTasks.unseenFinished ?? 0) > 0, tab: isOpen ? vm.selectedTab : .home, scrolledUp: isOpen && homeUI.scrolledUp,
                                status: workingStatus, responding: chat?.phase == .responding,
                                failed: chat?.showsFailure ?? false, historyOpen: isOpen && historyUI.selected != nil, speaking: !isOpen && vm.isSpeaking))
    }
    /// What the user sees and hears about: the open slot's pill, or the one floating under a closed notch.
    private var spokenPill: PillState { isOpen ? pill : closedPill.target ?? .hidden }
    private var floating: PillState? {
        ClosedPill.floating(pill, closed: !isOpen, handle: handleShown, voiceHere: voiceHere, otherOpen: vm.otherPanelOpen)
    }
    /// One pill view for the open slot and the floating spot, so opening with the pill out moves it instead of swapping it.
    private var composerShown: Bool { isOpen ? pill != .hidden : dropper.visible }
    /// Between the notch's bottom edge and the pill.
    private var composerGap: CGFloat { isOpen ? NotchMetrics.trayGap : NotchMetrics.dropGap }
    /// A tap on the status opens the panel, except dictation and the approval card.
    private var tapOpens: Bool { !isOpen && !closedPill.shown.isCard && !closedPill.shown.isVoice }

    var body: some View {
        ZStack(alignment: .top) {
            ZStack(alignment: .top) {
                if vm.attachCard.isOpen {
                    Rectangle().hitSurface()
                        .frame(width: layoutSize.width, height: size.height + NotchMetrics.trayGap + vm.trayHeight)
                        .onTapGesture { vm.attachCard.close() }
                }
                if let chat, composerShown {
                    NotchComposer(chat: chat, voice: voice, speechLevel: vm.speechLevel, state: isOpen ? pill : closedPill.shown, width: trayWidth,
                                  drop: isOpen ? 1 : dropper.progress, detached: !isOpen, notch: size, canFocus: !vm.isAutoOpened, card: vm.attachCard,
                                  stoppable: stoppable, onStop: stop,
                                  attachRoom: vm.attachRoom(composerTop: size.height + composerGap, composerWidth: trayWidth),
                                  onOpen: tapOpens ? { vm.open() } : nil, onContinue: {
                        if let id = historyUI.selected?.id { continueConversation(id) }
                    }, onBackToLatest: { vm.select(.home); homeUI.followLatest(); latestTick += 1 }, onTrayHeight: { vm.noteTrayHeight($0) },
                                  onMentionOpen: { vm.setMentionOpen($0) })
                    .offset(y: size.height + composerGap)
                    .rickAnimation(RickMotion.panel, value: size.height + composerGap)
                    .rickAnimation(RickMotion.panel, value: trayWidth)
                    .transition(reduceMotion ? .opacity : isOpen ? .offset(y: -18).combined(with: .opacity) : .identity)
                }
            }
            .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
            .rickAnimation(RickMotion.content, value: pill == .hidden)
            // The click-away layer under the tray must draw above the body to catch taps on it. At rest the tray stays behind, where the drop tucks into the notch.
            .zIndex(vm.attachCard.isMounted ? 1 : 0)
            attentionBadge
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
                        if handleShown { compactHandle.transition(.opacity) }
                    }
                    .scaleEffect(liftScale, anchor: .top)
                    .contentShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
                    .onHover { value in
                        hovering = value
                        if value, !voiceHere { vm.hoverEntered(delay: vm.isCompactResting ? 0.65 : 0.28, isStillHovering: { hovering }) } else { vm.hoverExited() }
                    }
                    .onTapGesture { if vm.state == .closed { vm.open() } }
                    .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
                    .rickAnimation(RickMotion.panel, value: size)
                    .rickAnimation(RickMotion.micro, value: hovering)

                VStack(spacing: 0) {
                    header.frame(height: vm.closedNotchSize.height)
                    ZStack(alignment: .top) {
                        content
                            .environment(\.attachmentStore, chat?.sessions.attachments)
                            .environment(\.cardSources, core?.cardSources)
                            .environment(\.memoryStore, core?.toolSystem.memory)
                            .environment(\.showMemory, { historyUI.section = .memory; vm.select(.history) })
                            .environment(\.replyPace) { chat?.replyPace() }
                            .buttonStyle(.rick())
                            .padding(.horizontal, NotchMetrics.bodyInset).padding(.top, RickSpacing.sm).padding(.bottom, RickSpacing.lg)
                            .frame(width: layoutSize.width,
                                   height: max(0, layoutSize.height - vm.closedNotchSize.height), alignment: .top)
                            // This transaction is unconditional: an inserted tab has
                            // no previous size for a value-based animation to compare.
                            .transaction { $0.animation = nil }
                            .id(vm.selectedTab)
                            .transition(.opacity)
                    }
                    .frame(width: vm.windowSize.width,
                           height: max(0, vm.windowSize.height - vm.closedNotchSize.height), alignment: .top)
                    .rickAnimation(RickMotion.content, value: vm.selectedTab)
                }
                .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
                .opacity(vm.state == .open ? 1 : 0)
                .environment(\.rickContentHidden, vm.state != .open)
                .rickAnimation(RickMotion.content, value: vm.state)
                .mask {
                    revealShape
                        .rickAnimation(RickMotion.panel, value: size)
                }
                .allowsHitTesting(vm.state == .open)
                .accessibilityHidden(vm.state != .open)
            }
            .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
            .contentShape(revealShape)
            .dropDestination(for: URL.self) { urls, _ in
                guard let chat else { return false }
                vm.open(on: .home)
                Task {
                    for url in urls {
                        if let attachment = await AttachmentLoader.loadOffMain(url: url, characters: chat.attachCharacters) { chat.addAttachment(attachment) }
                        else { chat.errorText = String(localized: "Couldn’t read \(url.lastPathComponent). Use an image, a document or a text file.") }
                    }
                }
                return !urls.isEmpty
            }
        }
        .animation(dropper.curve, value: dropper.progress)
        .preferredColorScheme(.dark)
        .environment(\.appearsActive, true)
        .transaction { if reduceMotion { $0.animation = nil } }
        .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
        .animation(nil, value: vm.windowSize)
        .onExitCommand {
            if vm.attachCard.isOpen { vm.attachCard.close() }
            else if voiceHere { voice?.cancel() }
            else if vm.selectedTab == .home, let approvals = core?.approvals, approvals.current != nil { approvals.decide(.deny) }
            else if core?.approvals.current == nil, chat?.canStop == true { chat?.interrupt() } else { vm.close() }
        }
        .onChange(of: floating, initial: true) { _, now in
            closedPill.follow(now, finishedCleanly: !isOpen && chat?.endedCleanly == true, atLimit: !isOpen && chat?.endedAtLimit == true)
        }
        .onChange(of: closedPill.target, initial: true) { _, target in
            if !isOpen { dropper.go(target != nil, reduceMotion: reduceMotion) }
        }
        .onChange(of: vm.state) { _, state in
            if state == .open {
                closedPill.follow(nil, finishedCleanly: false)
                dropper.reset()
                AppCatalog.shared.refresh()
                if awaitingApproval || awaitingAnswer { vm.select(.home) }
                core?.backgroundTasks.markSeen()
            }
        }
        .onChange(of: chat?.runID) { if isOpen { closeForSend() } }
        .onChange(of: vm.taskFocus) { _, id in
            guard let id else { return }
            historyUI.closeDetail()
            historyUI.section = .tasks
            historyUI.focusedTask = id
            vm.taskFocus = nil
        }
        .onChange(of: core?.approvals.current?.id) { _, id in
            if id != nil, vm.state == .open { vm.select(.home) }
        }
        .onChange(of: pill) { _, now in
            if now != .composer { vm.attachCard.close() }
        }
        .onChange(of: spokenPill.spoken()) { announce(spokenPill) }
        .onChange(of: pill.isCard, initial: true) { _, card in vm.showsCard = card }
        .onChange(of: core?.backgroundTasks.activeQuestion?.id) { _, id in
            if id != nil, vm.state == .open { vm.select(.home) }
        }
        .task(id: taskDoneShown ? core?.backgroundTasks.unseenFinished ?? 0 : 0) {
            guard taskDoneShown else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { core?.backgroundTasks.markSeen() }
        }
        .onChange(of: vm.selectedTab) { old, _ in
            guard old == .home else { return }
            homeUI.followLatest()
            chat?.errorText = nil
        }
        .onChange(of: homeUI.historyExtra) { _, extra in vm.setHomeHistoryExtra(extra) }
        // After the close animation, so the transcript does not relayout while it fades.
        .onChange(of: vm.isTransitioning) { _, transitioning in
            if !transitioning, vm.state == .closed { homeUI.followLatest(); vm.releaseHover() }
        }
        .onChange(of: vm.state == .open, initial: true) { _, open in
            if open { core?.refreshModelStatus() }
        }
    }

    private var stoppable: Bool { chat?.canStop == true || vm.isSpeaking }

    /// A run, or a reply still coming onto the screen, is interrupted, which cuts speech off too; other speech is cut off without touching the chat.
    private func stop() {
        if chat?.canStop == true || chat?.isRevealing == true { chat?.interrupt() } else { chat?.onInterrupt?() }
    }

    /// Said once as a state begins. A new tool inside `working` keeps its name, so it stays silent, and an approval announces itself.
    private func announce(_ state: PillState) {
        let detail = state == .working ? workingStatus?.title : state == .notice ? voice?.notice : nil
        // Speech is already audible, and VoiceOver would talk over it.
        if state != .speaking, let text = state.spoken(detail: detail) { AccessibilityNotification.Announcement(text).post() }
    }

        /// A run started with the notch open: the pill rides from the composer's slot to the floating spot while the panel closes. It starts at rest so it never retracts into the notch first.
    private func closeForSend() {
        if let pill = ClosedPill.floating(pill, closed: true, handle: vm.isCompactResting, voiceHere: voiceHere, otherOpen: vm.otherPanelOpen) {
            closedPill.follow(pill, finishedCleanly: false)
            dropper.rest()
        }
        vm.close(forSend: true)
    }

    private func continueConversation(_ id: String) {
        chat?.continueConversation(segmentID: id)
        historyUI.closeDetail()
        vm.select(.home)
    }

    /// The wrapper stays so the insertion has a stable parent to animate under.
    private var attentionBadge: some View {
        ZStack {
            if needsAttention { badgeButton.transition(reduceMotion ? .opacity : .scale(scale: 0.4, anchor: .top).combined(with: .opacity)) }
        }
        .rickAnimation(.budOut, value: needsAttention)
    }

    private var badgeButton: some View {
        Button { vm.open() } label: {
            HStack(spacing: RickSpacing.xxs) {
                Image(systemName: "hand.raised.fill")
                    .symbolEffect(.pulse, isActive: !reduceMotion)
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
        .accessibilityLabel("Rick needs your attention")
        .accessibilityHint("Opens Rick")
    }

    private var compactHandle: some View {
        Button { vm.open() } label: {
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
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: RickSpacing.lg) { tabButton(.home); tabButton(.history) }
            Color.clear.frame(width: vm.closedNotchSize.width + NotchMetrics.headerCameraReserve)
            tabButton(.settings)
                .frame(width: 2 * RickSize.notchTab.width + RickSpacing.lg, alignment: .trailing)
            Spacer(minLength: 0)
        }.padding(.top, RickSpacing.hair)
    }
    private func tabButton(_ tab: NotchViewModel.Tab) -> some View {
        Button { vm.select(tab) } label: {
            Image(systemName: tab.symbol)
                .font(.rickBody.weight(.medium))
                .frame(width: RickSize.notchTab.width, height: RickSize.notchTab.height)
        }
        .buttonStyle(RickTabStyle(selected: vm.selectedTab == tab, fillsSelection: true))
        .accessibilityAddTraits(vm.selectedTab == tab ? .isSelected : [])
        .keyboardShortcut(KeyEquivalent(Character("\((NotchViewModel.Tab.allCases.firstIndex(of: tab) ?? 0) + 1)")), modifiers: .command)
        .help(tab.label).accessibilityLabel(tab.label)
    }
    @ViewBuilder private var content: some View {
        if let core, let chat {
            switch vm.selectedTab {
            case .home:
                if !core.canChat && chat.messages.isEmpty {
                    RickEmptyState(symbol: "bubble.left.and.text.bubble.right", title: "\(core.modelStatus.title)",
                        message: "\(core.modelStatus.detail)",
                        actionTitle: "Apple Intelligence", action: { vm.select(.settings) })
                        .onAppear { vm.homeBodyHeight = 190; vm.homeBodyWidth = nil; homeUI.followLatest() }
                } else {
                    HomeView(chat: chat, ui: homeUI, onBodySizeChange: { size in
                        // Four device pixels, rounded up, so per-token growth retargets one spring instead of one per frame.
                        let step = 4 / displayScale
                        let height = (size.height / step).rounded(.up) * step, width = (size.width / step).rounded(.up) * step
                        guard height != vm.homeBodyHeight || width != vm.homeBodyWidth else { return }
                        withAnimation(RickMotion.panel) { vm.homeBodyHeight = height; vm.homeBodyWidth = width }
                    }, scrollToLatestTick: latestTick, isResizing: vm.isTransitioning, onOpenTask: { historyUI.section = .tasks; vm.select(.history) })
                    .id(chat.activeSegmentID)
                }
            case .history:
                HistoryTabView(core: core, chat: chat, ui: historyUI, onDelete: { chat.conversationDeleted($0) },
                               onContinue: continueConversation, onNewChat: {
                    historyUI.closeDetail()
                    chat.newSession()
                    vm.select(.home)
                }, onTaskResume: { vm.select(.home) })
            case .settings: SettingsView(core: core, draft: settingsDraft)
            }
        } else { ProgressView().controlSize(.small) }
    }
}
