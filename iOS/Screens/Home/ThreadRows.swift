import RChat
import RDesign
import SwiftChat
import SwiftUI

/// Turns a `ChatRow` into the swift-chat `Message` the transcript draws. One `switch`, no `AnyView`, and nothing computed here that the row does not already hold.
enum ThreadRows {
    static let rick = ChatRole.user(id: "rick", displayName: "Rick")

    @MainActor @ChatContentBuilder
    static func message(_ row: ChatRow, thread: ThreadModel) -> some ChatContent {
        switch row.kind {
        case .user:
            if row.media.isEmpty {
                Message(row.text, role: .me, timestamp: row.sentAt)
                    .messageStatus(delivery(of: row))
                    .messageFooter { RowFooter(note: note(of: row)) }
                    .contentVersion(row.contentVersion)
            } else {
                Message(row.text, role: .me, timestamp: row.sentAt)
                    .messageStatus(delivery(of: row))
                    .messageAttachment { RowMedia(media: row.media, alignment: .trailing) }
                    .messageFooter { RowFooter(note: note(of: row)) }
                    .contentVersion(row.contentVersion)
            }
        case .rick:
            if let reply = row.reply {
                Message("", role: rick, timestamp: row.sentAt)
                    .messageAttachment {
                        VStack(alignment: .leading, spacing: RickSpacing.xs) {
                            if !row.media.isEmpty { RowMedia(media: row.media, alignment: .leading) }
                            ReplyRichView(reply: reply, press: { press($0, thread: thread) })
                            if case .unavailable = reply.end { OpenSettingsButton() }
                            else if case .failed = reply.end, thread.newestReplyID == row.id { OpenSettingsButton(untilSetUp: true) }
                            else if case .limited = reply.end, thread.newestReplyID == row.id { ContinueButton(thread: thread) }
                        }
                    }
                    .contentVersion(row.contentVersion)
            } else if !row.media.isEmpty {
                Message(row.text, role: rick, timestamp: row.sentAt)
                    .messageAttachment { RowMedia(media: row.media, alignment: .leading) }
                    .contentVersion(row.contentVersion)
            } else {
                Message(row.text, role: rick, timestamp: row.sentAt)
                    .contentVersion(row.contentVersion)
            }
        case .system:
            Message(row.text, role: .system, timestamp: row.sentAt)
                .contentVersion(row.contentVersion)
        case .macWork, .approval, .approvalResolved, .taskReport:
            Message("", role: rick, timestamp: row.sentAt)
                .messageAttachment { card(row) }
                .contentVersion(row.contentVersion)
        }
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
                Button { if app.route.last != .settings { app.route.append(.settings) } } label: {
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

        var body: some View {
            if !thread.status.isRunning {
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Text("Stopped at its limit")
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickTextSecondary)
                    Button { Task { await thread.continueAfterLimit() } } label: {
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

    /// A line under a bubble. Sits in the transcript, so it scrolls and wraps with the text and never hides behind the input bar.
    private struct RowFooter: View {
        let note: String?

        var body: some View {
            if let note {
                Text(note)
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
