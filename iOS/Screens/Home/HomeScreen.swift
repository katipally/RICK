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
    @State private var flights: [SendFlight] = []
    @State private var transcript = TranscriptHandle()
    /// The message the next send answers.
    @State private var replying: ReplyQuote?
    @State private var reactions = 0
    /// The message a Delete from here waits on, until the person confirms.
    @State private var deleting: String?
    @State private var toast: String?

    var body: some View {
        let thread = app.thread
        TranscriptChat(thread: thread, transcript: transcript)
            .id(ChatIdentity(segment: thread.segmentID, loaded: thread.hasLoaded))
            .rickChat()
        .chatHeader { HomeHeader() }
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
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: RickSpacing.xs) {
                ConnectionStrip()
                RickComposer(thread: thread, focused: $composing, reply: replying, clearReply: { replying = nil }) { sent in
                    sends += 1
                    if let sent { flights.append(flights.last.map { SendFlight(text: sent.text, from: sent.from, after: $0.after, skipping: $0.skipping + 1) } ?? sent) }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if abs($0 - composerHeight) >= 0.5 { composerHeight = $0 } }
        }
        .background { TranscriptScroll(clearance: composerHeight, sends: sends, handle: transcript, onReply: startReply(to:)) }
        .overlay(alignment: .bottomTrailing) { JumpLayer(transcript: transcript, thread: thread, clearance: composerHeight) }
        .overlay {
            ForEach(flights) { sent in
                SendFlightView(flight: sent, thread: thread, transcript: transcript, clearance: composerHeight) { flights.removeAll { $0.id == sent.id } }
            }
        }
        .sensoryFeedback(RickHaptic.snap, trigger: transcript.armed)
        .sensoryFeedback(RickHaptic.push, trigger: reactions)
        .onChange(of: thread.segmentID) {
            replying = nil
            flights = []
        }
        .onChange(of: thread.sent) { sends += 1 }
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
        .modifier(MarksCovered())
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
}

/// Stops the clocks of the marks this screen draws while a sheet, a pushed page or the viewer covers it. Its own view, so a cover opening rebuilds this and not the screen.
private struct MarksCovered: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.environment(\.rickMarkCovered, sheetCovers || app.viewer.isOpen)
    }

    /// `RickSheet` opens as tall as its content, so the header and its mark stay on screen above it; every other sheet is large.
    private var sheetCovers: Bool {
        switch app.sheet {
        case nil, .yourMac, .macWork, .approval: false
        case .firstRun, .rickPanel, .browser, .voice: true
        }
    }
}

/// What the transcript is built for. swift-chat draws its empty view again only when a message changes, so a thread that loads empty needs a new transcript to show it.
private struct ChatIdentity: Hashable {
    let segment: String?
    let loaded: Bool
}

/// The transcript itself. It alone reads the rows and the status, so a token rebuilds this and not the screen around it.
private struct TranscriptChat: View {
    let thread: ThreadModel
    let transcript: TranscriptHandle

    var body: some View {
        Chat(thread.visibleRows, typingUsers: thread.awaitsReply ? [ThreadRows.rick] : []) { row in
            ThreadRows.message(row, thread: thread, transcript: transcript)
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
