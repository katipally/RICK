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
    @FocusState private var composing: Bool
    @State private var composerHeight: CGFloat = 0
    @State private var sends = 0
    @State private var transcript = TranscriptHandle()
    /// The message the next send answers.
    @State private var replying: ReplyQuote?
    @State private var reactions = 0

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
        .chatEmptyView { if thread.hasLoaded { EmptyThread() } }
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
                    ChatContextMenuItem(String(localized: "Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = row.text }
                }
                if row.kind == .rick, row.id == thread.rows.last?.id, !thread.status.isRunning {
                    ChatContextMenuItem(String(localized: "Try again"), systemImage: "arrow.clockwise") { Task { await thread.retry() } }
                }
                if settled, !row.text.isEmpty {
                    let reading = ReadAloud.shared.isReading(row.id)
                    ChatContextMenuItem(reading ? String(localized: "Stop reading") : String(localized: "Read aloud"), systemImage: reading ? "speaker.slash" : "speaker.wave.2") {
                        ReadAloud.shared.toggle(messageID: row.id, in: thread)
                    }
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
            RickComposer(thread: thread, focused: $composing, reply: replying, clearReply: { replying = nil }) { sends += 1 }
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
