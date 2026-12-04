import Foundation
import RHome
import RPhone
import UIKit
import UserNotifications

/// Owns the notification categories and posts Rick's replies as notifications when the app is not in front. Every reply carries a Reply field, and the answers Rick suggested become buttons.
/// The categories for those suggestions come from `ReplyCategories`, which the notification service extension shares.
actor ReplyNotifier {
    static let shared = ReplyNotifier()

    /// Read by the Notifications settings: false stops reply notifications, true is the default. The alerts for the Mac's replies follow it too (`NoticeAlerts.repliesOn`).
    static let enabledKey = NoticeAlerts.repliesKey
    /// The userInfo key the notification content extension reads; keep it in step with `NotificationViewController`.
    static let userInfoKey = "rick"
    private static let bodyMax = 300

    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard

    private init() {}

    // MARK: categories

    /// Everything the app registers at launch: the alert categories the Mac's notices use, the plain reply category and the slots in use.
    func registerAll() { center.setNotificationCategories(Self.base.union(ReplyCategories.registered())) }

    private static func review(_ options: UNNotificationActionOptions = [.foreground]) -> UNNotificationAction {
        UNNotificationAction(identifier: NoticeAlerts.reviewAction, title: String(localized: "Review"), options: options)
    }

    private static func decision(_ id: String, _ title: String, destructive: Bool = false, foreground: Bool = false) -> UNNotificationAction {
        var options: UNNotificationActionOptions = [.authenticationRequired]
        if destructive { options.insert(.destructive) }
        if foreground { options.insert(.foreground) }
        return UNNotificationAction(identifier: id, title: title, options: options)
    }

    private static var base: Set<UNNotificationCategory> {
        let deny = decision(NoticeAlerts.denyAction, String(localized: "Deny"), destructive: true)
        return [
            ReplyCategories.make(NoticeAlerts.reviewCategory, [review()]),
            ReplyCategories.make(NoticeAlerts.quickCategory, [decision(NoticeAlerts.approveAction, String(localized: "Approve")), deny, review()]),
            // Face ID needs the app on screen, so Approve opens it; Deny never needs a face.
            ReplyCategories.make(NoticeAlerts.secureCategory, [decision(NoticeAlerts.approveAction, String(localized: "Approve with Face ID"), foreground: true), deny, review()]),
            ReplyCategories.make(NoticeAlerts.replyCategory, [ReplyCategories.replyAction(), review()], grouped: true),
            ReplyCategories.make(NoticeAlerts.plainCategory, []),
            ReplyCategories.make(ReplyCategories.plainReply, [ReplyCategories.replyAction()], grouped: true),
        ]
    }

    // MARK: posting

    /// Posts `text` as Rick's reply in `thread` unless the person turned reply notifications off, notifications are not allowed, or the app is in front.
    func post(thread: String, message: String, title: String, text: String, replies: [String], peek: ThreadPeek.Snapshot) async {
        let inFront = await AppFocus.isActive
        guard defaults.object(forKey: Self.enabledKey) as? Bool ?? true, !inFront else { return }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: break
        default: return
        }
        ThreadPeek.write(peek, thread: thread)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = NoticePreview.line(text, limit: WorkLimits.titleMax)
        ReplyCategories.arrange(content, thread: thread)
        content.sound = .default
        content.categoryIdentifier = await ReplyCategories.category(for: replies)
        content.userInfo = [Self.userInfoKey: ["thread": thread, "message": message, "replies": replies]]
        do { try await center.add(UNNotificationRequest(identifier: "rick.reply." + message, content: content, trigger: nil)) } catch { RickLog.error("Could not post a reply notification: \(error.localizedDescription)") }
    }

    /// A line that needs no buttons: a reply that could not be sent, or a routine that ran.
    func note(title: String, body: String, thread: String?) async {
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(body.prefix(Self.bodyMax))
        if FocusGate.isFocused { content.interruptionLevel = .passive }
        if let thread { content.threadIdentifier = thread; content.categoryIdentifier = ReplyCategories.plainReply; content.userInfo = [Self.userInfoKey: ["thread": thread]] }
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: answering

    /// What a tapped reply notification asks for: the thread, and the words, from a suggestion or the Reply field.
    struct Answer: Sendable {
        var thread: String
        var text: String?
    }

    static func answer(to action: String, userText: String?, userInfo: [AnyHashable: Any]) -> Answer? {
        guard let info = userInfo[userInfoKey] as? [String: Any], let thread = info["thread"] as? String else { return nil }
        if action == ReplyCategories.replyField { return Answer(thread: thread, text: userText) }
        return Answer(thread: thread, text: ReplyCategories.quickReply(action, in: info["replies"] as? [String] ?? []))
    }
}

enum AppFocus {
    /// Whether the app is in front. The check reads UIKit, so it runs on the main actor.
    @MainActor static var isActive: Bool { UIApplication.shared.applicationState == .active }
}
