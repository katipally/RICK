import RChat
import RCore
import RDesign
import RStore
import SwiftChat
import SwiftUI

/// Turns a `ChatRow` into the swift-chat `Message` the transcript draws. One `switch`, no `AnyView`, and nothing computed here that the row does not already hold.
enum ThreadRows {
    static let rick = ChatRole.user(id: "rick", displayName: "Rick")

    @MainActor @ChatContentBuilder
    static func message(_ row: ChatRow, thread: ThreadModel, transcript: TranscriptHandle) -> some ChatContent {
        switch row.kind {
        case .user:
            userMessage(row, thread: thread, transcript: transcript)
        case .rick:
            rickMessage(row, thread: thread, transcript: transcript)
        case .system:
            Message(row.text, role: .system, timestamp: row.sentAt)
                .contentVersion(row.contentVersion)
        case .macWork, .approval, .approvalResolved, .taskReport:
            Message("", role: rick, timestamp: row.sentAt)
                .messageAttachment { card(row) }
                .contentVersion(row.contentVersion)
        }
    }

    /// A reply to an earlier message carries a quote card above its bubble. It rides in the attachment, the slot already drawn on the person's own messages; `messageHeader` did not show there.
    @MainActor
    private static func userMessage(_ row: ChatRow, thread: ThreadModel, transcript: TranscriptHandle) -> Message {
        let newest = thread.rows.last { $0.kind == .user }?.id == row.id
        let unanswered = newest && thread.notReady != nil
        var message = Message(row.text, role: .me, timestamp: row.sentAt)
            .messageStatus(row.delivery == .delivered && (!newest || unanswered) ? nil : delivery(of: row))
            .messageReactions(reactions(of: row))
            .messageFooter { RowFooter(row: row, note: note(of: row), thread: thread) }
            .contentVersion(row.contentVersion * 4 + (newest ? 2 : 0) + (unanswered ? 1 : 0))
        if !row.media.isEmpty || row.replyTo != nil {
            message = message.messageAttachment {
                VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                    if let quote = row.replyTo { QuoteHeader(quote: quote) { transcript.reveal(quote.id, in: thread.rows) } }
                    if !row.media.isEmpty { RowMedia(media: row.media, alignment: .trailing) }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        return message
    }

    @MainActor
    private static func rickMessage(_ row: ChatRow, thread: ThreadModel, transcript: TranscriptHandle) -> Message {
        let isNewest = thread.newestReplyID == row.id
        var message: Message
        if let reply = row.reply {
            message = Message("", role: rick, timestamp: row.sentAt)
                .messageAttachment {
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        if !row.media.isEmpty { RowMedia(media: row.media, alignment: .leading) }
                        VStack(alignment: .leading, spacing: RickSpacing.xs) {
                            ReplyRichView(reply: reply, streaming: reply.end == nil && isNewest, press: { press($0, thread: thread) },
                                          retry: retry(row, reply: reply, thread: thread))
                            if case .unavailable = reply.end { OpenSettingsButton() }
                            else if case .failed = reply.end, isNewest { OpenSettingsButton(untilSetUp: true) }
                            else if case .limited = reply.end, isNewest { ContinueButton(thread: thread, spending: reply.limit == .monthlySpend) }
                        }
                        .padding(.horizontal, RickSpacing.lg)
                        .padding(.vertical, RickSpacing.md)
                    }
                    .accessibilityActions {
                        if !row.text.isEmpty {
                            Button("Reply") { transcript.bridge?.swipe.onReply(row.id) }
                            Button("Copy") {
                                UIPasteboard.general.string = row.text
                                AccessibilityNotification.Announcement(String(localized: "Copied")).post()
                            }
                        }
                    }
                }
        } else {
            message = Message(row.text, role: rick, timestamp: row.sentAt)
            if !row.media.isEmpty { message = message.messageAttachment { RowMedia(media: row.media, alignment: .leading) } }
        }
        return message
            .messageReactions(reactions(of: row))
            .messageFooter { RowFooter(row: row, note: nil, thread: thread) }
            .contentVersion(row.contentVersion * 2 + (isNewest ? 1 : 0))
    }

    /// Retry beside the error of a failed reply, for any reply that has a message of the person's before it, not only the newest. Only a failed reply asks the thread.
    @MainActor
    private static func retry(_ row: ChatRow, reply: Reply, thread: ThreadModel) -> (() -> Void)? {
        guard case .failed = reply.end, thread.canRetry(reply: row.id) else { return nil }
        return { Task { await thread.retry(reply: row.id) } }
    }

    /// What the bubble wears: Rick's on the person's message, the person's on Rick's, one badge for an emoji both used. Sorted, so the order never changes between draws.
    static func reactions(of row: ChatRow) -> [ChatReaction] {
        var shown: [ChatReaction] = []
        for (actor, emoji) in row.reactions.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            let person = ChatReaction.Person(id: actor.rawValue, name: actor == .rick ? "Rick" : String(localized: "You"))
            if let i = shown.firstIndex(where: { $0.emoji == emoji }) {
                shown[i] = ChatReaction(emoji: emoji, people: shown[i].people + [person], isMine: shown[i].isMine || actor == .user)
            } else {
                shown.append(ChatReaction(emoji: emoji, people: [person], isMine: actor == .user))
            }
        }
        return shown
    }

    /// The work card, the approval card and its resolved form, and the task report. Each reads its own record by id, so none of them rebuilds the transcript.
    @ViewBuilder
    static func card(_ row: ChatRow) -> some View {
        switch row.kind {
        case .macWork(let id): MacWorkCard(taskID: id, fallback: row.text)
        case .approval(let id), .approvalResolved(let id): ApprovalCard(approvalID: id, fallback: row.text)
        case .taskReport(let id): TaskReportCard(taskID: id, text: row.text)
        case .user, .rick, .system: EmptyView()
        }
    }

    private static func press(_ text: String, thread: ThreadModel) -> Bool {
        Task { await thread.send(text, media: []) }
        return true
    }

    /// A message the Mac sent says so instead of "Delivered", which is only true of what this phone sent.
    private static func delivery(of row: ChatRow) -> ChatDeliveryStatus? {
        guard row.via == nil || row.via == .phone else { return nil }
        return switch row.delivery {
        case .sending: .sending
        case .sent: .sent
        case .delivered: .delivered
        case .failed: .failed
        case nil: nil
        }
    }

    private static func note(of row: ChatRow) -> String? {
        if case .failed(let reason) = row.delivery { return reason }
        return switch row.via {
        case .notch: String(localized: "Sent from Mac")
        case .phone, nil: nil
        }
    }

    /// The next step after a reply the model could not write because it is not set up: the model and its key live in Settings.
    /// A reply that reloaded after a relaunch only says it failed, so with `untilSetUp` the button shows while Settings still cannot run a turn.
    private struct OpenSettingsButton: View {
        @Environment(AppModel.self) private var app
        var untilSetUp = false

        var body: some View {
            if !untilSetUp || !app.settings.canRunTurn {
                Button { app.showPanel(compact: app.compact, page: .settings) } label: {
                    Text("Open Settings")
                        .font(.rickCaptionMedium)
                        .foregroundStyle(Color.rickAccent)
                        .padding(.horizontal, RickSpacing.lg)
                        .frame(minHeight: RickSize.hitTarget)
                        .background(Color.rickSurface, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Under the newest reply that stopped at its budget, since its work may be unfinished. Hidden while a turn runs, whose own reply replaces this one as the newest.
    private struct ContinueButton: View {
        let thread: ThreadModel
        /// Stopped at this month's spending limit, which only Continue goes past.
        let spending: Bool

        var body: some View {
            if !thread.status.isRunning {
                let note: LocalizedStringKey = spending ? "Budget reached: this month's spending limit in Settings > Usage was reached. Continue lets this chat run one more turn." : "Stopped at its limit"
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Text(note)
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickTextSecondary)
                    Button { Task { await thread.continueAfterLimit(passingSpendLimit: true) } } label: {
                        Text("Continue")
                            .font(.rickCaptionMedium)
                            .foregroundStyle(Color.rickAccent)
                            .padding(.horizontal, RickSpacing.lg)
                            .frame(minHeight: RickSize.hitTarget)
                            .background(Color.rickSurface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("Picks up where Rick stopped"))
                }
            }
        }
    }

    /// A line under a bubble, and the row's mark. Sits in the transcript, so it scrolls and wraps with the text and never hides behind the input bar.
    private struct RowFooter: View {
        let row: ChatRow
        let note: String?
        let thread: ThreadModel

        var body: some View {
            let resend: Bool = if case .failed = row.delivery { thread.canResend(row.id) } else { false }
            let chips = row.kind == .rick && !row.quickReplies.isEmpty && thread.newestReplyID == row.id && !thread.status.isRunning
            let browsed = thread.browsedReplyID == row.id
            let shown = note != nil || resend || chips || row.rating != nil || browsed
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                if let note {
                    Text(note)
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickTextTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if resend {
                    HStack(spacing: RickSpacing.sm) {
                        Button("Resend") { Task { await thread.resend(row.id) } }
                        Button("Edit") { thread.editUnsent(row.id) }
                    }
                    .font(.rickCaptionMedium)
                    .foregroundStyle(Color.rickAccent)
                    .buttonStyle(.plain)
                    .frame(minHeight: RickSize.hitTarget)
                }
                if browsed {
                    BrowserCard(onPhone: thread.browsedOnPhone, working: thread.status.isRunning && thread.newestReplyID == row.id)
                        .padding(.trailing, ChatTheme.incomingCardGap)
                }
                if chips {
                    QuickReplyChips(replies: row.quickReplies) { reply in Task { await thread.send(reply, media: []) } }
                }
                if let rating = row.rating {
                    Image(systemName: rating.value == .up ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickTextTertiary)
                        .accessibilityLabel(rating.value == .up ? Text("Rated helpful") : Text("Rated not helpful"))
                }
                RowMark(id: row.id, replyable: row.kind == .rick && !row.text.isEmpty)
            }
            .padding(.top, shown ? RickSpacing.xxs : 0)
        }
    }
}
