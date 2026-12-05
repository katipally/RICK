import Foundation
import RCore
import RPhone
import RStore
import RTurn

/// What Rick's finished reply does outside the chat: a notification with a Reply field and the answers Rick suggested while the app is not in front, and a Live Activity that keeps those answers one tap away
/// after the person leaves.
enum ReplyAlerts {
    static func finished(_ segment: String, _ result: TurnResult, sessions: SessionManager) async {
        guard result.failure == nil, result.replyStored else { return }
        let recent = await sessions.recentMessages(inSegment: segment, limit: ThreadPeek.maxLines)
        guard let reply = recent.last(where: { $0.role == .assistant }), reply.status == .complete else { return }
        let text = reply.reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let asked = recent.last(where: { $0.role == .user })?.createdAt
        let title = await sessions.segment(segment)?.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Rick"
        let peek = ThreadPeek.Snapshot(title: title, lines: recent.map { ThreadPeek.Line(fromUser: $0.role == .user, text: $0.reply.text) })
        await ReplyNotifier.shared.post(thread: segment, message: reply.id, title: title, text: text, replies: reply.quickReplies, peek: peek, startedAt: asked)
        await TaskActivityCenter.suggest(thread: segment, title: title, preview: text, replies: reply.quickReplies)
    }
}
