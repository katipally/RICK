import CloudKit
import Foundation
import GRDB
import RHome
import RStore
import RSync

/// The visible alerts for `Notice` records, for when the iPhone app is closed. CloudKit composes each alert on its own servers from the record's fields, so the text format
/// lives in the app's string catalog (the `notice.*` keys) and the record only supplies the title. One query subscription per kind, because a subscription carries one
/// alert format and one action category. CKSyncEngine keeps its own silent database subscription; these have their own IDs and never touch it.
public enum NoticeAlerts {
    /// Actions on the alert: "Review" only, so a request that needs a hold to allow can never be allowed from a banner.
    public static let reviewCategory = "rick.notice.review"
    public static let plainCategory = "rick.notice.plain"
    static let idPrefix = "rick-notice-"
    /// Bump on any change to what `subscriptions()` builds, so installs that saved the old definition save the new one.
    static let revision = 2

    private static let bodyKey = "notice.body"
    private static let desiredKeys = ["kind", "taskId", "approvalId"]

    private static let alerts: [(kind: WorkNotice.Kind, category: String)] = [
        (.needsYou, reviewCategory), (.question, plainCategory), (.finished, plainCategory), (.failed, plainCategory), (.nudge, plainCategory),
    ]

    static func subscriptionID(_ kind: WorkNotice.Kind) -> String { idPrefix + kind.rawValue }
    static func titleKey(_ kind: WorkNotice.Kind) -> String { "notice.\(kind.rawValue).title" }

    static func subscriptions() -> [CKQuerySubscription] {
        alerts.map { alert in
            let subscription = CKQuerySubscription(recordType: SyncType.notice.rawValue, predicate: NSPredicate(format: "kind == %@", alert.kind.rawValue),
                                                   subscriptionID: subscriptionID(alert.kind), options: [.firesOnRecordCreation])
            subscription.zoneID = SyncType.notice.zone.id
            let info = CKSubscription.NotificationInfo()
            info.titleLocalizationKey = titleKey(alert.kind)
            info.alertLocalizationKey = bodyKey
            info.alertLocalizationArgs = ["title"]
            info.soundName = "default"
            info.category = alert.category
            info.desiredKeys = desiredKeys
            info.shouldSendContentAvailable = true
            subscription.notificationInfo = info
            return subscription
        }
    }
}

/// Saves the alert subscriptions once per install and iCloud account. It runs after sync has started and again on each activation, which is when a missing account, a missing
/// network or a different account is picked up. Failures are logged and retried at the next call.
public actor NoticeAlertSubscriber {
    private static let stateKey = "alerts.subscribed"
    private let database: RickDatabase
    private let account: any SyncAccountProviding
    private let container: @Sendable () -> CKContainer
    private var running = false

    public init(database: RickDatabase, account: (any SyncAccountProviding)? = nil, container: @escaping @Sendable () -> CKContainer = { CKContainer(identifier: SyncZone.containerID) }) {
        self.database = database; self.container = container
        self.account = account ?? LiveSyncAccount(container: container)
    }

    public func ensure() async {
        guard !running else { return }
        running = true
        defer { running = false }
        guard await account.status() == nil, let user = try? await account.userRecordName() else { return }
        let marker = Data("\(SyncAccountID.hash(user)).\(NoticeAlerts.revision)".utf8)
        let saved = try? await database.reader.read { try Data.fetchOne($0, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [Self.stateKey]) }
        guard saved != marker else { return }
        do {
            let outcome = try await container().privateCloudDatabase.modifySubscriptions(saving: NoticeAlerts.subscriptions(), deleting: []).saveResults
            for case .failure(let error) in outcome.values { throw error }
            try await database.writer.write { try $0.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [Self.stateKey, marker]) }
        } catch {
            RickLog.error("The notice alerts could not be saved: \(RickLog.kind(error), privacy: .public)")
        }
    }
}

/// Where a tap on an alert goes, read from the CloudKit payload in the notification's `userInfo`.
public enum NoticeTarget: Equatable, Sendable {
    /// The request that raised the alert.
    case approval(String)
    /// An alert from before notices named their request. The notice names the Mac's task, which need not match the request's own, so the app falls back to the newest pending one.
    case newestApproval(task: String?)
    case task(String)

    public init?(userInfo: [AnyHashable: Any]) {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification,
              note.subscriptionID?.hasPrefix(NoticeAlerts.idPrefix) == true,
              let kind = (note.recordFields?["kind"] as? String).flatMap(WorkNotice.Kind.init(rawValue:)) else { return nil }
        let task = note.recordFields?["taskId"] as? String
        switch kind {
        case .needsYou: self = (note.recordFields?["approvalId"] as? String).map(NoticeTarget.approval) ?? .newestApproval(task: task)
        case .question, .finished, .failed: guard let task else { return nil }; self = .task(task)
        case .nudge: return nil
        }
    }
}
