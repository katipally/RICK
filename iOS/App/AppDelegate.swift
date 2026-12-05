import RPhone
import RSync
import UIKit
import UserNotifications

/// Silent CloudKit pushes need no permission, only a registration. The handler asks sync for a fetch and returns before the system's own limit.
/// Alerts (the Mac's notices) arrive through the same handler, so they sync too, and a tap on one opens its screen through `app`. A button on one of Rick's own reply notifications, or on the Mac's alerts,
/// does its work here and returns once it has handed the work on.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let fetchLimit = Duration.seconds(20)
    /// The same link arriving through the scene delegate and through SwiftUI's `onOpenURL` is one request.
    private static let linkEcho: TimeInterval = 1

    /// SwiftUI's `@UIApplicationDelegateAdaptor` puts its own object in `UIApplication.shared.delegate`, so a cast from there never finds this class.
    static weak var shared: AppDelegate?

    /// Set by the scene. A tap that launches the app arrives before it, so the target waits here.
    var app: AppModel? { didSet { deliver() } }
    private var tapped: NoticeTarget?
    private var link: DeepLink?
    private var lastLink: (url: URL, at: Date)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Self.shared = self
        UNUserNotificationCenter.current().delegate = self
        Task { await ReplyNotifier.shared.registerAll() }
        BackgroundWork.register()
        application.registerForRemoteNotifications()
        return true
    }

    // MARK: scenes

    /// A Home Screen quick action that launches the app arrives here and nowhere else: SwiftUI drops it. The scene delegate takes the ones that find the app already running, and the URLs, so a link works
    /// whichever of the two sees it first.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { route(QuickAction.link(for: item)) }
        let configuration = UISceneConfiguration(name: connectingSceneSession.configuration.name, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    /// A `rick://` URL, a quick action or a search result.
    func route(_ url: URL) {
        guard let link = DeepLink(url: url) else { return }
        if let last = lastLink, last.url == url, Date.now.timeIntervalSince(last.at) < Self.linkEcho { return }
        lastLink = (url, .now)
        route(link)
    }

    func route(_ link: DeepLink) {
        self.link = link
        deliver()
    }

    // MARK: notifications

    /// In the open thread the card is already there, so an alert for it stays silent. Anywhere else it is a quiet banner.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        nonisolated(unsafe) let notification = notification, done = completionHandler
        Task { @MainActor in done(presentation(of: notification)) }
    }

    /// UIKit asserts when this completion handler runs off the main thread, which the async form of the delegate method allows, so these two use the handler form and finish on the main actor.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let response = response, done = completionHandler
        Task { @MainActor in
            await respond(to: response)
            done()
        }
    }

    private func presentation(of notification: UNNotification) -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        let target = NoticeTarget(userInfo: info)
        // A reply from the Mac reaches the open app through sync, so it never needs a banner on top of it.
        if case .thread? = target { return [] }
        let routed = target != nil || info[ReplyNotifier.userInfoKey] != nil
        return showsInThread(routed) ? [] : [.banner, .list]
    }

    private func respond(to response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let content = response.notification.request.content
        let text = (response as? UNTextInputNotificationResponse)?.userText
        if let answer = ReplyNotifier.answer(to: action, userText: text, userInfo: content.userInfo) {
            if let words = answer.text { await RemoteActions.reply(words, in: answer.thread) } else { route(DeepLink.chat(answer.thread)) }
            return
        }
        // A reminder this iPhone alerted for itself, the only calendar trigger here, is answered on Activity.
        if response.notification.request.trigger is UNCalendarNotificationTrigger { return route(.activity) }
        guard let target = NoticeTarget(userInfo: content.userInfo) else { return }
        switch (action, target) {
        case (NoticeAlerts.denyAction, .approval(let id)): await answer(id, allow: false, verified: false, then: target)
        case (NoticeAlerts.approveAction, .approval(let id)):
            let secure = content.categoryIdentifier == NoticeAlerts.secureCategory
            let verified = secure ? await RemoteActions.verifyOwner(reason: String(localized: "Allow this request from your Mac")) : false
            await answer(id, allow: true, verified: verified, then: secure && !verified ? nil : target)
        case (_, .task(let task)) where action == ReplyCategories.replyField || action.hasPrefix(ReplyCategories.quickPrefix):
            // A suggestion button was put on the alert by the notification service extension; the words it stands for are still in the CloudKit payload.
            let words = action == ReplyCategories.replyField ? text : NoticeTarget.suggestion(userInfo: content.userInfo).flatMap { ReplyCategories.quickReply(action, in: $0.replies) }
            guard let words, let thread = await RemoteActions.thread(ofTask: task) else { return tap(target) }
            await RemoteActions.reply(words, in: thread)
        case (_, .thread(let thread)) where action == ReplyCategories.replyField || action.hasPrefix(ReplyCategories.quickPrefix):
            let words = action == ReplyCategories.replyField ? text : NoticeTarget.suggestion(userInfo: content.userInfo).flatMap { ReplyCategories.quickReply(action, in: $0.replies) }
            guard let words else { return tap(target) }
            await RemoteActions.reply(words, in: thread)
        case (UNNotificationDefaultActionIdentifier, _), (NoticeAlerts.reviewAction, _), (NoticeAlerts.approveAction, _), (NoticeAlerts.denyAction, _): tap(target)
        default: break
        }
    }

    /// Answers the request in place; when that cannot be done (it is gone, or needs more than this button), the card opens instead. `then` is nil when the person declined the face check.
    private nonisolated func answer(_ id: String, allow: Bool, verified: Bool, then target: NoticeTarget?) async {
        if await RemoteActions.decide(id, allow: allow, verified: verified) { return }
        if let target { await tap(target) }
    }

    private func showsInThread(_ routed: Bool) -> Bool { routed && app?.showsThread == true }

    private func tap(_ target: NoticeTarget) {
        tapped = target
        deliver()
    }

    private func deliver() {
        guard let app else { return }
        if let target = tapped {
            tapped = nil
            app.open(target)
        }
        if let link {
            self.link = nil
            app.open(link)
        }
    }

    /// A push can launch the app with no scene, so this builds the graph itself (it is shared with the scene) and starts sync, which is idempotent.
    /// The Mac's nudge for a reminder is the alert the person gets, so this phone drops its own for the same agenda id.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        if let reminder = NoticeTarget.reminder(userInfo: userInfo) {
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [reminder])
            center.removeDeliveredNotifications(withIdentifiers: [reminder])
        }
        guard let graph = try? await AppEnvironment.shared.resolve() else { return .failed }
        let limit = Self.fetchLimit
        let target = NoticeTarget(userInfo: userInfo), suggestion = NoticeTarget.suggestion(userInfo: userInfo)
        return await withTaskGroup(of: UIBackgroundFetchResult.self) { group in
            group.addTask {
                await graph.sync.start()
                await graph.sync.fetchNow(.push)
                await TaskActivityCenter.refresh(graph.services.work)
                if case .task(let task)? = target, let suggestion, let thread = await RemoteActions.thread(ofTask: task) {
                    await TaskActivityCenter.suggest(thread: thread, title: suggestion.title, preview: suggestion.title, replies: suggestion.replies)
                }
                if case .thread(let thread)? = target, let suggestion {
                    await TaskActivityCenter.suggest(thread: thread, title: suggestion.title, preview: suggestion.title, replies: suggestion.replies)
                }
                return .newData
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return .noData
            }
            let first = await group.next() ?? .noData
            group.cancelAll()
            return first
        }
    }
}

/// Takes what SwiftUI's own scene handling does not: a quick action chosen while the app is already running, and the URLs, which it also hands to `onOpenURL`.
@MainActor
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    private var delegate: AppDelegate? { AppDelegate.shared }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem) async -> Bool {
        delegate?.route(QuickAction.link(for: shortcutItem))
        return true
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        for context in connectionOptions.urlContexts { delegate?.route(context.url) }
        for activity in connectionOptions.userActivities { if let link = DeepLink(activity: activity) { delegate?.route(link.url) } }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        for context in contexts { delegate?.route(context.url) }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        if let link = DeepLink(activity: userActivity) { delegate?.route(link.url) }
    }
}

/// The Home Screen's quick actions (`UIApplicationShortcutItems` in Info.plist) and where each leads.
enum QuickAction {
    static func link(for item: UIApplicationShortcutItem) -> DeepLink {
        switch item.type {
        case "com.katipally.rick.shortcut.voice": .voice
        case "com.katipally.rick.shortcut.camera": .camera
        default: .newChat
        }
    }
}
