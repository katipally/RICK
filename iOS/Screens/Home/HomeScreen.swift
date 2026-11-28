import RCore
import RDesign
import RPhone
import SwiftChat
import SwiftUI
import UIKit

/// The home screen is the main chat: swift-chat's transcript, Rick's header pinned above it and Rick's own composer below.
struct HomeScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @FocusState private var composing: Bool
    @State private var composerHeight: CGFloat = 0
    @State private var sends = 0
    @State private var transcript = TranscriptHandle()
    /// The message the next send answers.
    @State private var replying: ReplyQuote?
    @State private var reactions = 0
    /// The message a Delete from here waits on, until the person confirms.
    @State private var deleting: String?
    @State private var toast: String?

    var body: some View {
        let thread = app.thread
        Chat(thread.rows, typingUsers: awaitsReply(thread) ? [ThreadRows.rick] : []) { row in
            ThreadRows.message(row, thread: thread, transcript: transcript)
        }
        .id(thread.segmentID)
        .rickChat()
        .chatHeader {
            HomeHeader()
                .background(alignment: .top) { HeaderScrim() }
        }
        .chatScrollToBottomButtonHidden(true)
        .chatReactionBloom(!reduceMotion)
        .chatEmptyView {
            if let failure = thread.openFailure {
                RickErrorRow(failure) { thread.retryOpening(); Task { await app.bootstrap() } }.padding(RickSpacing.lg)
            } else if thread.hasLoaded {
                EmptyThread()
            }
        }
        .onChatBackgroundTap { composing = false }
        .chatLoadsOlderMessages { await thread.loadOlder() }
        .chatHasOlderMessages(thread.hasOlder)
        .onMessagesEvictable { ids in thread.evict(Array(ids)) }
        .chatMessageContextMenu { (id: String) in
            if let row = thread.rows.first(where: { $0.id == id }) {
                let settled = row.kind == .rick && !thread.isStreaming(row.id)
                if settled {
                    ChatContextMenuItem.tapbacks(ThreadRows.reactions(of: row)) { emoji in
                        reactions += 1
                        thread.setReaction(messageID: row.id, emoji: row.reactions[.user] == emoji ? nil : emoji, actor: .user)
                    }
                    Divider()
                }
                if settled, !row.text.isEmpty {
                    ChatContextMenuItem(String(localized: "Reply"), systemImage: "arrowshape.turn.up.left") { startReply(to: row.id) }
                }
                if !row.text.isEmpty {
                    ChatContextMenuItem(String(localized: "Copy"), systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = row.text
                        toast = String(localized: "Copied")
                    }
                }
                if row.kind == .user, thread.isStored(row.id), !thread.status.isRunning {
                    ChatContextMenuItem(String(localized: "Edit"), systemImage: "pencil") { Task { await thread.beginEdit(row.id) } }
                    ChatContextMenuItem(String(localized: "Try again from here"), systemImage: "arrow.clockwise") { Task { await thread.replay(from: row.id) } }
                }
                if row.kind == .rick, settled, thread.canRetry(reply: row.id) {
                    ChatContextMenuItem(String(localized: "Try again"), systemImage: "arrow.clockwise") {
                        Task { if row.id == thread.rows.last?.id { await thread.retry() } else { await thread.retry(reply: row.id) } }
                    }
                }
                if settled, !row.text.isEmpty {
                    let reading = ReadAloud.shared.isReading(row.id)
                    ChatContextMenuItem(reading ? String(localized: "Stop reading") : String(localized: "Read aloud"), systemImage: reading ? "speaker.slash" : "speaker.wave.2") {
                        ReadAloud.shared.toggle(messageID: row.id, in: thread)
                    }
                }
                if (row.kind == .user || row.kind == .rick), thread.isStored(row.id), !thread.status.isRunning {
                    ChatContextMenuItem(String(localized: "Delete from here"), systemImage: "trash", destructive: true) { deleting = row.id }
                }
                if settled {
                    ChatContextMenuItem(String(localized: "Helpful"), systemImage: row.rating?.value == .up ? "hand.thumbsup.fill" : "hand.thumbsup") {
                        thread.rate(messageID: row.id, value: row.rating?.value == .up ? nil : .up)
                    }
                    ChatContextMenuItem(String(localized: "Not helpful"), systemImage: row.rating?.value == .down ? "hand.thumbsdown.fill" : "hand.thumbsdown") {
                        thread.rate(messageID: row.id, value: row.rating?.value == .down ? nil : .down)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: RickSpacing.xs) {
                ConnectionStrip()
                RickComposer(thread: thread, focused: $composing, reply: replying, clearReply: { replying = nil }) { sends += 1 }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
        }
        .background { TranscriptScroll(clearance: composerHeight, sends: sends, handle: transcript, onReply: startReply(to:)) }
        .overlay(alignment: .bottomTrailing) {
            if transcript.awayFromLatest {
                JumpButtons(transcript: transcript, thread: thread)
                    .padding(.trailing, RickSpacing.lg)
                    .padding(.bottom, composerHeight + RickSpacing.sm)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: RickMotion.pressScale, anchor: .bottomTrailing)))
            }
        }
        .rickAnimation(.morph, value: transcript.awayFromLatest)
        .sensoryFeedback(RickHaptic.snap, trigger: transcript.armed)
        .sensoryFeedback(RickHaptic.push, trigger: reactions)
        .onChange(of: thread.segmentID) { replying = nil }
        .background { LiveWorkInterest() }
        .background { shortcuts }
        .rickToast($toast)
        .sensoryFeedback(RickHaptic.commit, trigger: toast) { _, new in new != nil }
        .confirmationDialog("Delete this message and everything after it?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                guard let id = deleting else { return }
                deleting = nil
                Task { if await thread.delete(from: id), let quote = replying, !thread.isStored(quote.id) { replying = nil } }
            }
        } message: {
            Text("They are removed from your other devices too.")
        }
    }

    /// New chat and Search on a keyboard. Invisible, and out of the accessibility tree, since the header's menu already offers both.
    private var shortcuts: some View {
        let compact = sizeClass != .regular
        return Group {
            Button("New chat") { app.choose { Task { if let id = await app.chats.newSideChat() { await app.thread.show(segment: id) } } } }
                .keyboardShortcut("n", modifiers: .command)
            Button("Search chats") { app.choose { app.searchChats(compact: compact) } }
                .keyboardShortcut("f", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Puts the message in the chip above the composer and brings up the keyboard, so the next message answers it.
    private func startReply(to id: String) {
        guard let row = app.thread.rows.first(where: { $0.id == id }), !app.thread.isStreaming(id) else { return }
        replying = row.quote
        composing = true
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
