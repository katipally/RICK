import CloudKit
import CryptoKit
import Foundation

public enum SyncAccountID {
    /// What `sync_state` remembers of the signed-in account: a digest, so the record name itself is never stored.
    public static func hash(_ userRecordName: String) -> String {
        SHA256.hash(data: Data(userRecordName.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Thrown by `SyncCoordinator.eraseRemote()` when there is no engine to ask iCloud to delete the data.
public struct SyncUnavailableError: LocalizedError {
    public var errorDescription: String? { String(localized: "iCloud is not available, so nothing was removed from iCloud.") }
}

extension SyncStatus {
    /// What a failed fetch or send means for the person: offline, signed out, or a problem worth showing. Never a crash.
    init(failure error: any Error) {
        switch (error as? CKError)?.code {
        case .networkUnavailable?, .networkFailure?: self = .offline
        case .notAuthenticated?: self = .unavailable(.noAccount)
        case .accountTemporarilyUnavailable?: self = .unavailable(.temporarilyUnavailable)
        case .managedAccountRestricted?: self = .unavailable(.restricted)
        case .missingEntitlement?, .badContainer?: self = .unavailable(.couldNotDetermine)
        case .quotaExceeded?: self = .error(String(localized: "iCloud storage is full."))
        default: self = .error(String(localized: "iCloud sync hit a problem. It will try again."))
        }
    }
}
