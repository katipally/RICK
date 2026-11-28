import CloudKit
import UserNotifications

/// Gives the alert for a Mac task's question or end the buttons its notice suggested. CloudKit fixes an alert's category on its servers, so the subscription asks for mutable content and this swaps the category
/// for the slot category of those suggestions (`ReplyCategories`). An alert without suggestions, or one this cannot finish in time, is delivered as it arrived.
@objc(RickNotificationService)
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var original: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock { handler = contentHandler; original = request.content }
        guard let suggestion = Self.suggestion(in: request.content.userInfo) else { return finish(category: nil, thread: nil) }
        Task { self.finish(category: await ReplyCategories.category(for: suggestion.replies), thread: suggestion.thread) }
    }

    override func serviceExtensionTimeWillExpire() { finish(category: nil, thread: nil) }

    /// Hands the content over once; whichever of the work and the deadline comes second finds nothing to do.
    private func finish(category: String?, thread: String?) {
        let pending = lock.withLock { defer { self.handler = nil }; return self.handler.flatMap { done in self.original.map { (done, $0) } } }
        guard let (deliver, content) = pending else { return }
        guard let category, let mutable = content.mutableCopy() as? UNMutableNotificationContent else { return deliver(content) }
        mutable.categoryIdentifier = category
        if let thread { mutable.threadIdentifier = thread }
        deliver(mutable)
    }

    /// The suggested answers in the notice record the CloudKit payload carries (its `replies` key holds a JSON array), and the Mac task they belong to, which groups the alerts of one task.
    private static func suggestion(in userInfo: [AnyHashable: Any]) -> (replies: [String], thread: String?)? {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification,
              let json = note.recordFields?["replies"] as? String, let replies = try? JSONDecoder().decode([String].self, from: Data(json.utf8)), !replies.isEmpty else { return nil }
        return (replies, (note.recordFields?["taskId"] as? String).map { "rick.task." + $0 })
    }
}
