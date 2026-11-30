import RChat
import SwiftUI

/// The Chats tab: the live conversation, or the switcher between the main chat and the side chats. The list is where a visit to another tab ends up.
struct ChatsTabView: View {
    let core: RickCore
    let chat: ChatStore
    @Bindable var ui: HistoryUIState
    let homeUI: HomeUIState
    let vm: NotchViewModel
    var scrollToLatestTick = 0
    var onDelete: (String) -> Void
    var onSwitch: (String) -> Void
    @State private var report = SettingsReport()
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The pass before this one was out of sight: the tab or the panel was hidden, so a mode that changes as it comes back swaps at once.
    @State private var wasHidden = true

    var body: some View {
        ZStack(alignment: .top) {
            mode.rickSwap(vm.chatsMode, forward: vm.chatsMode == .live, animated: !(hidden || wasHidden))
        }
        .onChange(of: hidden, initial: true) { wasHidden = hidden }
        .environment(\.settingsReport, report)
    }

    @ViewBuilder private var mode: some View {
        switch vm.chatsMode {
        case .live: live
        case .list: list
        }
    }

    /// The bar and the gap under it are what `NotchViewModel.chatsBarHeight` adds to the panel.
    private var live: some View {
        let shown = vm.showsChatsBar
        return VStack(spacing: 0) {
            HStack(spacing: RickSpacing.sm) {
                Button { vm.select(.chats, landing: .list) } label: {
                    Label("Chats", systemImage: "chevron.left").lineLimit(1)
                }
                .buttonStyle(.rick(.secondary, size: .compact))
                .accessibilityHint("Shows the main chat and the side chats")
                Spacer(minLength: 0)
            }
            .frame(height: RickSize.iconAction)
            .frame(height: shown ? RickSize.iconAction : 0, alignment: .top)
            .padding(.bottom, shown ? RickSpacing.sm : 0)
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : -RickSpacing.sm)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
            .rickAnimation(.snap, value: shown)
            if let blocker = core.modelBlocker, chat.messages.isEmpty {
                RickEmptyState(symbol: blocker.kind == .offline ? "wifi.slash" : "bubble.left.and.text.bubble.right",
                    title: blocker.kind == .noModelSelected ? "Choose a model" : blocker.kind == .offline ? "Offline" : "Model not ready",
                    message: "\(blocker.message)",
                    actionTitle: blocker.kind == .noModelSelected ? "Set up Rick" : "Open Settings",
                    action: { if blocker.kind == .noModelSelected { OnboardingLauncher.shared.show() } else { vm.select(.settings) } })
                    .onAppear { vm.homeBodyHeight = NotchMetrics.greetingHeight; vm.homeBodyWidth = nil; homeUI.followLatest() }
            } else {
                HomeView(chat: chat, ui: homeUI, vm: vm, scrollToLatestTick: scrollToLatestTick, isResizing: vm.isTransitioning)
                    .id(chat.activeSegmentID)
            }
        }
    }

    private var list: some View {
        VStack(spacing: RickSpacing.md) {
            SettingsBanner(report: report)
            HistoryView(chat: chat, inbox: core.inbox, ui: ui, onDelete: onDelete, onSwitch: onSwitch,
                        onShowLive: { vm.select(.chats) }, onShowActivity: { vm.routinesRequested = true; vm.select(.routines) })
        }
    }
}
