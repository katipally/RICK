import RPhone
import RSync
import UIKit
import UserNotifications

/// Silent CloudKit pushes need no permission, only a registration. The handler asks sync for a fetch and returns before the system's own limit.
/// Alerts (the Mac's notices) arrive through the same handler, so they sync too, and a tap on one opens its screen through `app`.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let fetchLimit = Duration.seconds(20)
    private nonisolated static let reviewAction = "rick.notice.review.action"

    /// Set by the scene. A tap that launches the app arrives before it, so the target waits here.
    var app: AppModel? { didSet { deliver() } }
    private var tapped: NoticeTarget?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // "Review" and no "Allow": allowing from a banner would skip the hold that high-risk requests require.
        let review = UNNotificationAction(identifier: Self.reviewAction, title: String(localized: "Review"), options: .foreground)
        center.setNotificationCategories([
            UNNotificationCategory(identifier: NoticeAlerts.reviewCategory, actions: [review], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NoticeAlerts.plainCategory, actions: [], intentIdentifiers: [], options: []),
        ])
        application.registerForRemoteNotifications()
        return true
    }

    /// In the open thread the card is already there, so an alert for it stays silent. Anywhere else it is a quiet banner.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let routed = NoticeTarget(userInfo: notification.request.content.userInfo) != nil
        return await showsInThread(routed) ? [] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier || response.actionIdentifier == Self.reviewAction,
              let target = NoticeTarget(userInfo: response.notification.request.content.userInfo) else { return }
        await tap(target)
    }

    private func showsInThread(_ routed: Bool) -> Bool { routed && app?.showsThread == true }

    private func tap(_ target: NoticeTarget) {
        tapped = target
        deliver()
    }

    private func deliver() {
        guard let target = tapped, let app else { return }
        tapped = nil
        app.open(target)
    }

    /// A push can launch the app with no scene, so this builds the graph itself (it is shared with the scene) and starts sync, which is idempotent.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return .failed }
        let limit = Self.fetchLimit
        return await withTaskGroup(of: UIBackgroundFetchResult.self) { group in
            group.addTask {
                await graph.sync.start()
                await graph.sync.fetchNow(.push)
                await TaskActivityCenter.refresh(graph.services.work)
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
