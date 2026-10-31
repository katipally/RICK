import SwiftUI

struct NotchView: View {
    @Bindable var vm: NotchViewModel
    var core: RickCore?
    var chat: ChatStore?
    @State private var historyUI = HistoryUIState()
    @State private var homeUI = HomeUIState()
    @State private var settingsDraft = SettingsDraft()
    @State private var latestTick = 0
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    private var size: CGSize { vm.state == .open ? vm.currentOpenContentSize : vm.restingSize }
    /// Content always lays out at the open size; only the clip around it animates.
    private var layoutSize: CGSize { vm.currentOpenContentSize }
    private var handleShown: Bool { vm.state == .closed && vm.isCompactResting }
    private var corners: (top: CGFloat, bottom: CGFloat) {
        vm.state == .open ? NotchMetrics.cornerOpen : NotchMetrics.cornerClosed
    }
    private var shadowOn: Bool { vm.state == .open || (hovering && !handleShown) }
    /// Closed-notch hover grows the shape by `hoverLift` points; the open panel never scales.
    private var liftScale: CGFloat {
        reduceMotion || vm.state == .open || handleShown || !hovering ? 1 : 1 + NotchMetrics.hoverLift / size.width
    }
    private var awaitingApproval: Bool { core?.approvals.current != nil }
    /// A request arrived while the notch is closed: it pulses and shows a badge instead of opening over the user's work.
    private var needsAttention: Bool { vm.state == .closed && awaitingApproval }
    private var trayMode: NotchTrayMode {
        if awaitingApproval { return .awaitingApproval }
        if vm.selectedTab == .home, homeUI.scrolledUp { return .backToLatest }
        if chat?.phase == .responding { return .stop }
        if vm.selectedTab == .home { return .composer }
        if vm.selectedTab == .history, historyUI.selected != nil { return .continueChat }
        return .hidden
    }

    var body: some View {
        ZStack(alignment: .top) {
            ZStack(alignment: .top) {
                if let chat, vm.state == .open, trayMode != .hidden {
                    NotchTray(mode: trayMode, chat: chat, onContinue: {
                        if let id = historyUI.selected?.id { continueConversation(id) }
                    }, onBackToLatest: { vm.select(.home); homeUI.followLatest(); latestTick += 1 })
                    .frame(width: min(layoutSize.width - 24, 380))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { vm.noteTrayHeight($0) }
                    .offset(y: size.height + NotchMetrics.trayGap)
                    .rickAnimation(RickMotion.panel, value: size)
                    .transition(reduceMotion ? .opacity : .offset(y: -18).combined(with: .opacity))
                }
            }
            .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
            .rickAnimation(RickMotion.content, value: trayMode)
            if needsAttention { attentionBadge }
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
                    .shadow(color: .black.opacity(NotchMetrics.shadowOpacity * (shadowOn ? 1 : 0)),
                            radius: reduceMotion ? NotchMetrics.shadowRadius : NotchMetrics.shadowRadius * (shadowOn ? 1 : 0),
                            y: reduceMotion ? 0 : NotchMetrics.shadowOffsetY * (shadowOn ? 1 : 0))
                    .contentShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
                    .onHover { value in
                        hovering = value
                        if value { vm.hoverEntered(delay: vm.isCompactResting ? 0.65 : 0.28, isStillHovering: { hovering }) } else { vm.hoverExited() }
                    }
                    .onTapGesture { if vm.state == .closed { vm.open() } }
                    .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
                    .rickAnimation(RickMotion.panel, value: size)
                    .rickAnimation(RickMotion.micro, value: hovering)
                    .shadow(color: needsAttention ? Color.rickWarning.opacity(0.5) : .clear, radius: 10)

                VStack(spacing: 0) {
                    header.frame(height: vm.closedNotchSize.height)
                    ZStack(alignment: .top) {
                        content
                            .environment(\.attachmentStore, chat?.sessions.attachments)
                            .padding(.horizontal, 34).padding(.top, 8).padding(.bottom, 16)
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
                var added = false
                for url in urls {
                    if let attachment = AttachmentLoader.load(url: url) { chat.addAttachment(attachment); added = true }
                    else { chat.errorText = "Couldn’t read \(url.lastPathComponent). Use an image or UTF-8 text file." }
                }
                vm.open(on: .home)
                return added
            }
        }
        .preferredColorScheme(.dark)
        .transaction { if reduceMotion { $0.animation = nil } }
        .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
        .animation(nil, value: vm.windowSize)
        .onExitCommand {
            if vm.selectedTab == .home, let approvals = core?.approvals, approvals.current != nil { approvals.decide(.deny) } else { vm.close() }
        }
        .onChange(of: vm.state) { _, state in
            if state == .open, awaitingApproval { vm.select(.home) }
        }
        .onChange(of: core?.approvals.current?.id) { _, id in
            if id != nil, vm.state == .open { vm.select(.home) }
        }
        .onChange(of: vm.selectedTab) { old, _ in
            guard old == .home else { return }
            homeUI.followLatest()
            chat?.errorText = nil
        }
        .onChange(of: homeUI.historyExtra) { _, extra in vm.setHomeHistoryExtra(extra) }
        // After the close animation, so the transcript does not relayout while it fades.
        .onChange(of: vm.isTransitioning) { _, transitioning in
            if !transitioning, vm.state == .closed { homeUI.followLatest() }
        }
        .task(id: vm.state == .open) {
            guard vm.state == .open else { return }
            while !Task.isCancelled {
                core?.refreshModelStatus()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func continueConversation(_ id: String) {
        chat?.continueConversation(segmentID: id)
        historyUI.closeDetail()
        vm.select(.home)
    }

    private var attentionBadge: some View {
        Button { vm.open() } label: {
            HStack(spacing: 4) {
                Image(systemName: "hand.raised.fill")
                    .symbolEffect(.pulse, isActive: !reduceMotion)
                if let count = core?.approvals.queue.count, count > 1 { Text("\(count)").monospacedDigit() }
            }
            .font(.rickFootnote.weight(.bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(Color.rickWarning))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .offset(y: size.height + 6)
        .accessibilityLabel("Rick needs your approval")
        .accessibilityHint("Opens Rick")
    }

    private var compactHandle: some View {
        Button { vm.open() } label: {
            Capsule()
                .fill(needsAttention ? Color.rickWarning : .white.opacity(hovering ? 0.85 : 0.6))
                .frame(width: 28, height: 2)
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
            HStack(spacing: 16) { tabButton(.home); tabButton(.history) }
            Color.clear.frame(width: vm.closedNotchSize.width + NotchMetrics.headerCameraReserve)
            tabButton(.settings)
                .frame(width: 76, alignment: .trailing)
            Spacer(minLength: 0)
        }.padding(.top, 2)
    }
    private func tabButton(_ tab: NotchViewModel.Tab) -> some View {
        Button { vm.select(tab) } label: {
            Image(systemName: tab.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(vm.selectedTab == tab ? .white : .white.opacity(0.58))
                .frame(width: 30, height: 26)
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(.white.opacity(vm.selectedTab == tab ? 0.12 : 0))
                }
                .rickAnimation(RickMotion.content, value: vm.selectedTab)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\((NotchViewModel.Tab.allCases.firstIndex(of: tab) ?? 0) + 1)")), modifiers: .command)
        .help(tab.label).accessibilityLabel(tab.label)
    }
    @ViewBuilder private var content: some View {
        if let core, let chat {
            switch vm.selectedTab {
            case .home:
                if !core.canChat && chat.messages.isEmpty {
                    RickEmptyState(symbol: "bubble.left.and.text.bubble.right", title: core.modelStatus.title,
                        message: core.modelStatus.detail,
                        actionTitle: "Apple Intelligence", action: { vm.select(.settings) })
                        .onAppear { vm.homeBodyHeight = 190; homeUI.followLatest() }
                } else {
                    HomeView(chat: chat, ui: homeUI, onBodyHeightChange: { height in
                        // Four device pixels, rounded up, so per-token growth retargets one spring instead of one per frame.
                        let step = 4 / displayScale
                        let quantized = (height / step).rounded(.up) * step
                        guard quantized != vm.homeBodyHeight else { return }
                        withAnimation(RickMotion.panel) { vm.homeBodyHeight = quantized }
                    }, scrollToLatestTick: latestTick, isResizing: vm.isTransitioning)
                    .id(chat.activeSegmentID)
                }
            case .history:
                HistoryView(sessions: chat.sessions, ui: historyUI, onDelete: { chat.conversationDeleted($0) },
                            onContinue: continueConversation, onNewChat: {
                    historyUI.closeDetail()
                    chat.newSession()
                    vm.select(.home)
                })
                    .disabled(chat.phase != .idle)
            case .settings: SettingsView(core: core, draft: settingsDraft, chat: chat, onTaskResume: { vm.select(.home) })
            }
        } else { ProgressView().controlSize(.small) }
    }
}
