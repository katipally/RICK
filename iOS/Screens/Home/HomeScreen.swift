import RDesign
import RPhone
import SwiftChat
import SwiftUI
import UIKit

/// The home screen is the main chat: swift-chat's transcript, Rick's header pinned above it and Rick's own composer below.
struct HomeScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsMenu = false
    @FocusState private var composing: Bool
    /// Where the header ends, in window coordinates: the menu hangs from it.
    @State private var headerBottom: CGFloat = 0
    @State private var composerHeight: CGFloat = 0
    @State private var sends = 0

    var body: some View {
        let thread = app.thread
        Chat(thread.rows, typingUsers: awaitsReply(thread) ? [ThreadRows.rick] : []) { row in
            ThreadRows.message(row, thread: thread)
        }
        .id(thread.segmentID)
        .rickChat()
        .chatHeader {
            HomeHeader(showsMenu: $showsMenu)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { headerBottom = $0 }
        }
        .chatEmptyView { if thread.hasLoaded { EmptyThread() } }
        .onChatBackgroundTap { composing = false }
        .chatLoadsOlderMessages { await thread.loadOlder() }
        .chatHasOlderMessages(thread.hasOlder)
        .onMessagesEvictable { ids in thread.evict(Array(ids)) }
        .chatMessageContextMenu { (id: String) in
            if let row = thread.rows.first(where: { $0.id == id }) {
                if !row.text.isEmpty {
                    ChatContextMenuItem(String(localized: "Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = row.text }
                }
                if row.kind == .rick, row.id == thread.rows.last?.id, !thread.status.isRunning {
                    ChatContextMenuItem(String(localized: "Try again"), systemImage: "arrow.clockwise") { Task { await thread.retry() } }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RickComposer(thread: thread, focused: $composing) { sends += 1 }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
        }
        .background { TranscriptScroll(clearance: composerHeight, sends: sends) }
        .overlay { if showsMenu { menu } }
        .rickAnimation(showsMenu ? Animation.spring(RickMotion.calm) : RickMotion.page, value: showsMenu)
        .background { LiveWorkInterest() }
    }

    /// The menu and the scrim behind it. The scrim starts under the header so the header's button stays live and undimmed.
    private var menu: some View {
        ZStack(alignment: .topTrailing) {
            Color.rickScrim
                .padding(.top, headerBottom)
                .onTapGesture { showsMenu = false }
                .accessibilityHidden(true)
            HomeMenu(isPresented: $showsMenu)
                .padding(.top, headerBottom)
                .padding(.trailing, RickSpacing.lg)
                .padding(.leading, RickSpacing.lg)
        }
        .ignoresSafeArea()
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .topTrailing)))
    }

    /// Typing dots while a turn runs and nothing of the reply has landed yet.
    private func awaitsReply(_ thread: ThreadModel) -> Bool {
        switch thread.status {
        case .thinking, .step: thread.rows.last.map { $0.kind != .rick || ($0.text.isEmpty && $0.reply == nil) } ?? true
        case .idle, .needsYou, .macWorking, .failed: false
        }
    }
}

/// Tells the work model whether this screen is showing something that moves: a Mac task or an approval in this thread, on screen, in the foreground.
/// Its own view, so the work snapshot changing rebuilds this and not the transcript.
private struct LiveWorkInterest: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var owner = UUID()

    var body: some View {
        let work = app.work
        let segment = app.thread.segmentID
        let active = work.snapshot.tasks.contains { !$0.state.isTerminal && $0.conversation == segment }
            || work.snapshot.approvals.contains { $0.state == .pending }
        Color.clear
            .onChange(of: visible && scenePhase == .active && active, initial: true) { _, on in work.setLiveInterest(on, owner: owner) }
            .onAppear { visible = true }
            .onDisappear {
                visible = false
                work.setLiveInterest(false, owner: owner)
            }
    }
}
