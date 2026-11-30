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
    /// "Review" only: the request is one the phone may not allow from a banner (`RemoteApprovalPolicy`).
    public static let reviewCategory = "rick.notice.review"
    /// Approve and Deny in place, for a request of low or medium risk.
    public static let quickCategory = "rick.notice.approve"
    /// Approve and Deny behind the device's authentication, for a high-stakes request.
    public static let secureCategory = "rick.notice.approve.secure"
    /// A Reply field, for a Mac task's question or its end. These alerts are mutable: the phone's notification service extension swaps the category for one with the suggested answers as buttons.
    public static let replyCategory = "rick.notice.reply"
    public static let plainCategory = "rick.notice.plain"
    public static let reviewAction = "rick.notice.review.action", approveAction = "rick.notice.approve.action", denyAction = "rick.notice.deny.action"
    static let idPrefix = "rick-notice-"
    /// Bump on any change to what `subscriptions()` builds, so installs that saved the old definition save the new one.
    static let revision = 5

    private static let bodyKey = "notice.body"
    private static let desiredKeys = ["kind", "taskId", "approvalId", "title", "replies"]

    private static let alerts: [(kind: WorkNotice.Kind, category: String)] = [
        (.needsYou, reviewCategory), (.needsYouQuick, quickCategory), (.needsYouSecure, secureCategory),
        (.question, replyCategory), (.finished, replyCategory), (.failed, replyCategory), (.nudge, plainCategory),
    ]

    /// The alerts as Settings groups them. A muted group has no subscription, so CloudKit sends nothing for it.
    public enum Group: String, CaseIterable, Sendable, Identifiable {
        case needsYou, questions, results, nudges
        public var id: String { rawValue }
        var kinds: [WorkNotice.Kind] {
            switch self {
            case .needsYou: [.needsYou, .needsYouQuick, .needsYouSecure]
            case .questions: [.question]
            case .results: [.finished, .failed]
            case .nudges: [.nudge]
            }
        }
    }

    private static let mutedKey = "notice.muted"
    private static var defaults: UserDefaults { UserDefaults(suiteName: ContextConsent.suite) ?? .standard }

    public static var muted: Set<Group> {
        get { Set((defaults.stringArray(forKey: mutedKey) ?? []).compactMap(Group.init(rawValue:))) }
        set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: mutedKey) }
    }

    static func subscriptionID(_ kind: WorkNotice.Kind) -> String { idPrefix + kind.rawValue }

    /// The subscriptions of the kinds that are muted, for deleting.
    static func mutedSubscriptionIDs() -> [String] { muted.flatMap(\.kinds).map(subscriptionID) }
    static func titleKey(_ kind: WorkNotice.Kind) -> String { "notice.\(kind.rawValue).title" }

    static func subscriptions() -> [CKQuerySubscription] {
        let off = Set(muted.flatMap(\.kinds))
        return alerts.filter { !off.contains($0.kind) }.map { alert in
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
            info.shouldSendMutableContent = alert.category == replyCategory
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
    private var rerun = false

    public init(database: RickDatabase, account: (any SyncAccountProviding)? = nil, container: @escaping @Sendable () -> CKContainer = { CKContainer(identifier: SyncZone.containerID) }) {
        self.database = database; self.container = container
        self.account = account ?? LiveSyncAccount(container: container)
    }

    /// A call made while a pass runs asks for another one, since the account or the mute set it saw may have changed.
    public func ensure() async {
        guard !running else { rerun = true; return }
        running = true
        defer { running = false }
        repeat {
            rerun = false
            await subscribe()
        } while rerun
    }

    private func subscribe() async {
        guard await account.status() == nil, let user = try? await account.userRecordName() else { return }
        let marker = Data("\(SyncAccountID.hash(user)).\(NoticeAlerts.revision).\(NoticeAlerts.muted.map(\.rawValue).sorted().joined(separator: ","))".utf8)
        let saved = try? await database.reader.read { try Data.fetchOne($0, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [Self.stateKey]) }
        guard saved != marker else { return }
        do {
            let cloud = container().privateCloudDatabase
            // Apart from the saves: a delete of a subscription CloudKit never had fails, and in one atomic batch it would take the saves down with it.
            let muted = NoticeAlerts.mutedSubscriptionIDs()
            if !muted.isEmpty { _ = try? await cloud.modifySubscriptions(saving: [], deleting: muted) }
            let wanted = NoticeAlerts.subscriptions()
            if !wanted.isEmpty {
                let refused = try await cloud.modifySubscriptions(saving: wanted, deleting: []).saveResults.values.compactMap { result -> CKError? in
                    if case .failure(let error) = result { error as? CKError } else { nil }
                }
                // One refused subscription fails the rest of the atomic batch with `batchRequestFailed`; the error worth logging is the one that is not.
                if let cause = refused.first(where: { $0.code != .batchRequestFailed }) ?? refused.first { throw cause }
            }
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

    /// What the alert's notice suggested the person answer, and its title. The service extension turns them into the alert's buttons; the app also offers them in the Island.
    public static func suggestion(userInfo: [AnyHashable: Any]) -> (title: String, replies: [String])? {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification, note.subscriptionID?.hasPrefix(NoticeAlerts.idPrefix) == true,
              let json = note.recordFields?["replies"] as? String, let replies = try? JSONDecoder().decode([String].self, from: Data(json.utf8)), !replies.isEmpty else { return nil }
        return (note.recordFields?["title"] as? String ?? "Rick", replies)
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification,
              note.subscriptionID?.hasPrefix(NoticeAlerts.idPrefix) == true,
              let kind = (note.recordFields?["kind"] as? String).flatMap(WorkNotice.Kind.init(rawValue:)) else { return nil }
        let task = note.recordFields?["taskId"] as? String
        switch kind {
        case .needsYou, .needsYouQuick, .needsYouSecure: self = (note.recordFields?["approvalId"] as? String).map(NoticeTarget.approval) ?? .newestApproval(task: task)
        case .question, .finished, .failed: guard let task else { return nil }; self = .task(task)
        case .nudge: return nil
        }
    }
}
