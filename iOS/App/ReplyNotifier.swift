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

    /// Posts `text` as Rick's reply in `thread` unless the person turned reply notifications off, notifications are not allowed, or the app is in front. `startedAt` is when the person asked, which decides whether quiet hours hold it.
    func post(thread: String, message: String, title: String, text: String, replies: [String], peek: ThreadPeek.Snapshot, startedAt: Date?) async {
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
        do { try await deliver(content, id: "rick.reply." + message, startedAt: startedAt) } catch { RickLog.error("Could not post a reply notification: \(error.localizedDescription)") }
    }

    /// A line that needs no buttons, such as a reply that could not be sent.
    func note(title: String, body: String, thread: String?) async {
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(body.prefix(Self.bodyMax))
        if FocusGate.isFocused { content.interruptionLevel = .passive }
        if let thread { content.threadIdentifier = thread; content.categoryIdentifier = ReplyCategories.plainReply; content.userInfo = [Self.userInfoKey: ["thread": thread]] }
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: quiet hours

    /// Where a held alert keeps when it was raised (seconds since 1970), so it can be held again when the quiet hours change.
    private static let raisedKey = "rickRaised"

    /// Shows `content` now, or when the quiet hours it was raised in end.
    func deliver(_ content: UNMutableNotificationContent, id: String, startedAt: Date? = nil) async throws {
        let raised = Date.now
        let release = await releaseDate(raised: raised, startedAt: startedAt)
        if release != nil { content.userInfo[Self.raisedKey] = raised.timeIntervalSince1970 }
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: release.map(Self.trigger)))
    }

    /// When quiet hours hold an alert raised now, posts it for the end of them and returns true; otherwise returns false and the caller shows it.
    func hold(title: String, body: String, id: String) async -> Bool {
        guard await releaseDate(raised: .now, startedAt: nil) != nil else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(body.prefix(Self.bodyMax))
        content.sound = .default
        do { try await deliver(content, id: id) } catch { RickLog.error("Could not hold an alert: \(error.localizedDescription)") }
        return true
    }

    /// Holds every alert still waiting by the quiet hours as they are now; one raised outside them is shown at once. O(h) for h pending alerts.
    func rescheduleHeld() async {
        for request in await center.pendingNotificationRequests() {
            guard let raised = request.content.userInfo[Self.raisedKey] as? TimeInterval else { continue }
            let release = await releaseDate(raised: Date(timeIntervalSince1970: raised), startedAt: nil)
            try? await center.add(UNNotificationRequest(identifier: request.identifier, content: request.content, trigger: Self.trigger(until: release ?? .now)))
        }
    }

    /// Takes back what is held or showing for `thread`, because the person is reading it. O(p + d) for p pending and d delivered requests.
    func withdraw(thread: String) async {
        func ids(_ requests: [UNNotificationRequest]) -> [String] {
            requests.filter { ($0.content.userInfo[Self.userInfoKey] as? [String: Any])?["thread"] as? String == thread }.map(\.identifier)
        }
        center.removePendingNotificationRequests(withIdentifiers: ids(await center.pendingNotificationRequests()))
        center.removeDeliveredNotifications(withIdentifiers: ids(await center.deliveredNotifications().map(\.request)))
    }

    private func releaseDate(raised: Date, startedAt: Date?) async -> Date? {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return nil }
        return await QuietAlerts.releaseDate(raised: raised, startedAt: startedAt, settings: graph.settings.value.proactive)
    }

    /// A time-interval trigger must be positive, so an alert that is already due goes in a second.
    private static func trigger(until date: Date) -> UNTimeIntervalNotificationTrigger {
        UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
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
