import CloudKit
import UserNotifications

/// Gives the alert for a Mac task's question, end or reply its conversation's stack and the buttons its notice suggested. CloudKit fixes an alert's category on its servers, so the subscription asks for mutable content and this swaps the category
/// for the slot category of those suggestions (`ReplyCategories`). An alert without suggestions keeps its own buttons and is only stacked; one this cannot finish in time is delivered as it arrived.
@objc(RickNotificationService)
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var original: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock { handler = contentHandler; original = request.content }
        guard let alert = Self.alert(in: request.content.userInfo) else { return finish(category: nil, thread: nil) }
        Task {
            var category: String?
            if !alert.replies.isEmpty { category = await ReplyCategories.category(for: alert.replies) }
            self.finish(category: category, thread: alert.thread)
        }
    }

    override func serviceExtensionTimeWillExpire() { finish(category: nil, thread: nil) }

    /// Hands the content over once; whichever of the work and the deadline comes second finds nothing to do.
    private func finish(category: String?, thread: String?) {
        let pending = lock.withLock { defer { self.handler = nil }; return self.handler.flatMap { done in self.original.map { (done, $0) } } }
        guard let (deliver, content) = pending else { return }
        guard category != nil || thread != nil, let mutable = content.mutableCopy() as? UNMutableNotificationContent else { return deliver(content) }
        if let category { mutable.categoryIdentifier = category }
        if let thread { ReplyCategories.arrange(mutable, thread: thread) }
        deliver(mutable)
    }

    /// The suggested answers in the notice record the CloudKit payload carries (its `replies` key holds a JSON array, absent when there are none), and the group of alerts they belong to: a Mac task's, or the conversation of a reply, which the phone's own reply notifications group under as well.
    private static func alert(in userInfo: [AnyHashable: Any]) -> (replies: [String], thread: String?)? {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification else { return nil }
        let replies = (note.recordFields?["replies"] as? String).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        let isReply = note.recordFields?["kind"] as? String == "reply"
        return (replies, (note.recordFields?["taskId"] as? String).map { isReply ? $0 : "rick.task." + $0 })
    }
}
