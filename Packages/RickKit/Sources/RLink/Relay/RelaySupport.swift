import CloudKit
import Foundation
import OSLog

/// Why a CloudKit call failed, sorted by what the caller does about it.
public enum RelayFailure: Error, Equatable, Sendable {
    /// Throttled or busy: try again after this long. CloudKit names the wait itself; the caller must not come back sooner.
    case retry(after: TimeInterval)
    case signedOut, restricted, quota, offline
    /// The saved change token is too old: fetch everything again.
    case tokenExpired
    case zoneMissing
    case other(String)

    private static let log = Logger(subsystem: "com.rick.app", category: "relay")

    public init(_ error: Error) {
        if let known = error as? RelayFailure { self = known; return }
        guard let cloud = error as? CKError else {
            Self.log.error("iCloud call failed: \(error.localizedDescription, privacy: .public)")
            self = .other(error.localizedDescription)
            return
        }
        switch cloud.code {
        case .partialFailure:
            for (item, failure) in cloud.partialErrorsByItemID ?? [:] {
                Self.log.error("iCloud item \(String(describing: item), privacy: .public) failed, code \((failure as NSError).code, privacy: .public): \(failure.localizedDescription, privacy: .public)")
            }
            if let first = cloud.partialErrorsByItemID?.values.first { self = RelayFailure(first) } else { self = .other(cloud.localizedDescription) }
        case .requestRateLimited, .zoneBusy, .serviceUnavailable: self = .retry(after: cloud.retryAfterSeconds ?? 5)
        case .notAuthenticated, .accountTemporarilyUnavailable: self = .signedOut
        case .managedAccountRestricted, .permissionFailure: self = .restricted
        case .quotaExceeded: self = .quota
        case .networkUnavailable, .networkFailure: self = .offline
        case .changeTokenExpired: self = .tokenExpired
        case .zoneNotFound, .userDeletedZone: self = .zoneMissing
        default:
            Self.log.error("iCloud call failed, code \(cloud.code.rawValue, privacy: .public): \(cloud.localizedDescription, privacy: .public)")
            self = .other(cloud.localizedDescription)
        }
    }
}

extension Relay {
    /// The Mac's poll while it works on a phone's offer.
    public static let meetInterval: TimeInterval = 2

    /// Seconds between the Mac's polls. CloudKit's silent push only hastens a poll: it goes out at low priority and may be delayed, coalesced or dropped,
    /// so the timer must stand alone for whoever is waiting. An offer being answered is the fastest, an unwritten acknowledgement next, and idle is the 30 s a new phone waits to be noticed.
    public static func pollInterval(waiting: Bool, meeting: Bool = false) -> TimeInterval {
        meeting ? meetInterval : waiting ? 10 : 30
    }

    public static let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    public static let databaseSubscriptionID = "rick-db"
    static let legacyAlertSubscriptionPrefix = "rick-alert-"

    /// The silent push that tells a device the zone changed. Needs the push entitlement; without it a device polls.
    public static func databaseSubscription() -> CKDatabaseSubscription {
        let subscription = CKDatabaseSubscription(subscriptionID: databaseSubscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        return subscription
    }
}
