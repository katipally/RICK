import SwiftUI

struct NotchView: View {
    @Bindable var vm: NotchViewModel
    var core: RickCore?
    var chat: ChatStore?
    @State private var historyOpenSegmentID: String?
    @State private var homeScrolledUp = false
    @State private var latestTick = 0
    @State private var hovering = false
    @State private var pulse = false
    @Namespace private var tabs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var size: CGSize { vm.state == .open ? vm.currentOpenContentSize : vm.restingSize }
    private var corners: (top: CGFloat, bottom: CGFloat) {
        vm.state == .open ? NotchMetrics.cornerOpen : NotchMetrics.cornerClosed
    }
    private var shadowOn: Bool { vm.state == .open || hovering }
    /// Closed-notch hover grows the shape by `hoverLift` points; the open panel never scales.
    private var liftScale: CGFloat {
        reduceMotion || vm.state == .open || !hovering ? 1 : 1 + NotchMetrics.hoverLift / size.width
    }
    private var awaitingApproval: Bool { core?.approvals.current != nil }
    /// A request arrived while the notch is closed: it pulses and shows a badge instead of opening over the user's work.
    private var needsAttention: Bool { vm.state == .closed && awaitingApproval }
    private var trayMode: NotchTrayMode {
        if awaitingApproval { return .awaitingApproval }
        if vm.selectedTab == .home, homeScrolledUp { return .backToLatest }
        if chat?.phase == .responding { return .stop }
        if vm.selectedTab == .home { return .composer }
        if vm.selectedTab == .history, historyOpenSegmentID != nil { return .continueChat }
        return .hidden
    }

    var body: some View {
        ZStack(alignment: .top) {
            if let chat, vm.state == .open, trayMode != .hidden {
                NotchTray(mode: trayMode, chat: chat, onContinue: {
                    guard let id = historyOpenSegmentID else { return }
                    chat.continueConversation(segmentID: id)
                    vm.selectedTab = .home
                }, onBackToLatest: { vm.selectedTab = .home; homeScrolledUp = false; latestTick += 1 })
                .frame(width: min(size.width - 24, 380))
                .offset(y: size.height + NotchMetrics.trayGap)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if needsAttention { attentionBadge }
            if vm.state == .closed && vm.isCompactResting {
                compactHandle
            } else {
                VStack(spacing: 0) {
                    if vm.state == .open {
                        header.frame(height: vm.closedNotchSize.height)
                        content
                            .environment(\.attachmentStore, chat?.sessions.attachments)
                            .padding(.horizontal, 34).padding(.top, 8).padding(.bottom, 16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .transition(.opacity)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .top)
                .background {
                    NotchSurface(isExpanded: vm.state == .open,
                                 topCornerRadius: corners.top, bottomCornerRadius: corners.bottom,
                                 cameraHeight: vm.closedNotchSize.height)
                }
                .background(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom).hitSurface())
                .clipShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
                .contentShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
                .scaleEffect(liftScale, anchor: .top)
                .shadow(color: .black.opacity(NotchMetrics.shadowOpacity * (shadowOn ? 1 : 0)),
                        radius: reduceMotion ? NotchMetrics.shadowRadius : NotchMetrics.shadowRadius * (shadowOn ? 1 : 0),
                        y: reduceMotion ? 0 : NotchMetrics.shadowOffsetY * (shadowOn ? 1 : 0))
                // Hover has no state change to ride on, so it needs its own curve. Open and close
                // changes keep the transaction curve above, which retargets from the in-flight value.
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : NotchAnimation.open, value: hovering)
                .shadow(color: needsAttention ? Color.rickWarning.opacity(pulse ? 0.7 : 0.2) : .clear, radius: 10)
                .onHover { value in
                    hovering = value
                    if value { vm.hoverEntered() } else { vm.hoverExited() }
                }
                .onTapGesture { if vm.state == .closed { vm.open() } }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let chat else { return false }
                    var added = false
                    for url in urls {
                        if let attachment = AttachmentLoader.load(url: url) { chat.addAttachment(attachment); added = true }
                        else { chat.errorText = "Couldn’t read \(url.lastPathComponent). Use an image or UTF-8 text file." }
                    }
                    vm.selectedTab = .home
                    vm.open()
                    return added
                }
            }
        }
        .preferredColorScheme(.dark)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : NotchAnimation.open, value: vm.state)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : NotchAnimation.tab, value: vm.selectedTab)
        .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
        .animation(nil, value: vm.windowSize)
        .onExitCommand {
            if vm.selectedTab == .home, let approvals = core?.approvals, approvals.current != nil { approvals.decide(.deny) } else { vm.close() }
        }
        .onChange(of: vm.state) { _, state in
            if state == .open, awaitingApproval { vm.selectedTab = .home }
        }
        .onChange(of: core?.approvals.current?.id) { _, id in
            if id != nil, vm.state == .open { vm.selectedTab = .home }
        }
        .onChange(of: needsAttention, initial: true) { _, attention in
            pulse = false
            guard attention, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
        .task {
            while !Task.isCancelled {
                core?.refreshModelStatus()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private var attentionBadge: some View {
        Button { vm.open() } label: {
            HStack(spacing: 4) {
                Image(systemName: "hand.raised.fill")
                if let count = core?.approvals.queue.count, count > 1 { Text("\(count)").monospacedDigit() }
            }
            .font(.rickFootnote.weight(.bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(Color.rickWarning))
            .scaleEffect(pulse ? 1.08 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .offset(y: size.height + 6)
        .onHover { value in
            if value { vm.hoverEntered() } else { vm.hoverExited() }
        }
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
        .onHover { value in
            hovering = value
            if value { vm.hoverEntered(delay: 0.65) } else { vm.hoverExited() }
        }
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
        Button { vm.selectedTab = tab } label: {
            Image(systemName: tab.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(vm.selectedTab == tab ? .white : .white.opacity(0.58))
                .frame(width: 30, height: 26)
                .background {
                    if vm.selectedTab == tab {
                        RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.12))
                            .matchedGeometryEffect(id: "selectedTab", in: tabs)
                    }
                }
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
                        actionTitle: "Apple Intelligence", action: { vm.selectedTab = .settings })
                        .onAppear { vm.homeBodyHeight = 190 }
                } else {
                    HomeView(chat: chat, onBodyHeightChange: { height in
                        if abs((vm.homeBodyHeight ?? 0) - height) > 0.5 { vm.homeBodyHeight = height }
                    }, scrollToLatestTick: latestTick,
                    onScrolledUpChange: { homeScrolledUp = $0 })
                }
            case .history:
                HistoryView(sessions: chat.sessions, onDelete: { chat.conversationDeleted($0) }, onContinue: { id in
                    chat.continueConversation(segmentID: id); vm.selectedTab = .home
                }, onNewChat: {
                    historyOpenSegmentID = nil
                    homeScrolledUp = false
                    chat.newSession()
                    vm.selectedTab = .home
                }, openSegmentID: $historyOpenSegmentID)
                    .disabled(chat.phase != .idle)
            case .settings: SettingsView(core: core)
            }
        } else { ProgressView().controlSize(.small) }
    }
}
