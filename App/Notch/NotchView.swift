import SwiftUI

struct NotchView: View {
    @Bindable var vm: NotchViewModel
    var core: RickCore?
    var chat: ChatStore?
    @State private var historyOpenSegmentID: String?
    @State private var homeScrolledUp = false
    @State private var latestTick = 0
    @State private var hovering = false
    @Namespace private var tabs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var size: CGSize { vm.state == .open ? vm.currentOpenContentSize : vm.closedNotchSize }
    private var corners: (top: CGFloat, bottom: CGFloat) {
        vm.state == .open ? NotchMetrics.cornerOpen : NotchMetrics.cornerClosed
    }
    private var trayMode: NotchTrayMode {
        if chat?.phase == .responding { return .stop }
        if vm.selectedTab == .home { return homeScrolledUp ? .backToLatest : .composer }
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
                }, onBackToLatest: { homeScrolledUp = false; latestTick += 1 })
                .frame(width: min(size.width - 24, 380))
                .offset(y: size.height + NotchMetrics.trayGap)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if chat?.phase == .responding {
                NotchGlow(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom,
                    intensity: vm.state == .open ? 0.85 : 0.4, slowPulse: vm.state == .closed)
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                if vm.state == .open {
                    header.frame(height: vm.closedNotchSize.height)
                    content
                        .padding(.horizontal, 34).padding(.top, 8).padding(.bottom, 16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .background(.black)
            .clipShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
            .contentShape(NotchShape(topCornerRadius: corners.top, bottomCornerRadius: corners.bottom))
            .shadow(color: (vm.state == .open || hovering) ? .black.opacity(0.7) : .clear, radius: 8)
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
        .frame(width: vm.windowSize.width, height: vm.windowSize.height, alignment: .top)
        .preferredColorScheme(.dark)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : NotchAnimation.open, value: vm.state)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : NotchAnimation.tab, value: vm.selectedTab)
        .animation(.smooth(duration: 0.35), value: vm.homeBodyHeight)
        .onExitCommand { vm.close() }
        .task {
            while !Task.isCancelled {
                core?.refreshModelStatus()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 16) { tabButton(.home); tabButton(.history) }
            Color.clear.frame(width: vm.closedNotchSize.width + NotchMetrics.headerCameraReserve)
            HStack(spacing: 16) {
                Text("Rick").font(.rickCaption.weight(.medium)).foregroundStyle(Color.rickTextSecondary)
                tabButton(.settings)
            }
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
                if !core.modelStatus.isAvailable && chat.messages.isEmpty {
                    RickEmptyState(symbol: "bubble.left.and.text.bubble.right", title: core.modelStatus.title,
                        message: core.modelStatus.detail,
                        actionTitle: "Apple Intelligence", action: { vm.selectedTab = .settings })
                        .onAppear { vm.homeBodyHeight = 190 }
                } else {
                    HomeView(chat: chat, onBodyHeightChange: { height in
                        if abs((vm.homeBodyHeight ?? 0) - height) > 4 { vm.homeBodyHeight = height }
                    }, onNewSession: { chat.newSession() }, scrollToLatestTick: latestTick,
                    onScrolledUpChange: { homeScrolledUp = $0 })
                }
            case .history:
                HistoryView(sessions: chat.sessions, onDelete: { chat.conversationDeleted($0) }, onContinue: { id in
                    chat.continueConversation(segmentID: id); vm.selectedTab = .home
                }, openSegmentID: $historyOpenSegmentID)
                    .disabled(chat.phase == .responding)
            case .settings: SettingsView(core: core)
            }
        } else { ProgressView().controlSize(.small) }
    }
}
