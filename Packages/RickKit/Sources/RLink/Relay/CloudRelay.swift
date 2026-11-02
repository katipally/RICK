import CloudKit
import Foundation

public enum RelayAccount: Equatable, Sendable {
    case available, signedOut, restricted
    case unavailable(String)
}

public struct RelayChanges: Sendable {
    public var items: [RelayItem] = []
    public var deleted: [String] = []
    /// Names of records of a type an earlier version stored, for the Mac to delete.
    public var legacy: [String] = []
}

/// The Mac's and the phone's side of the iCloud records: one custom zone in the person's private CloudKit database, so nothing is shared with anyone
/// and nothing costs anything. The caller owns when to sync; this saves, deletes and reads changes, and sorts failures into `RelayFailure`.
public actor CloudRelay {
    private let container: CKContainer
    private let zone = Relay.zoneID
    private var zoneReady = false
    private var token: CKServerChangeToken?

    /// Only call this when the app carries the iCloud entitlement for `containerID`: CloudKit raises an Objective-C exception otherwise.
    public init(containerID: String, token: Data? = nil) {
        container = CKContainer(identifier: containerID)
        self.token = token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
    }

    /// Persist this after each fetch so a restart asks only for what changed.
    public var tokenData: Data? { token.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) } }

    public func account() async -> RelayAccount {
        do {
            switch try await container.accountStatus() {
            case .available: return .available
            case .noAccount, .temporarilyUnavailable: return .signedOut
            case .restricted: return .restricted
            case .couldNotDetermine: return .unavailable("iCloud did not answer.")
            @unknown default: return .unavailable("iCloud is in a state this version does not know.")
            }
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    /// Creates the zone and the silent push subscription, unless this device has saved it already, and drops the visible alert subscriptions an earlier version saved.
    public func prepare(subscribing subscription: CKSubscription? = nil) async throws {
        try await ensureZone()
        guard let subscription else { return }
        let have = try await attempt { try await self.container.privateCloudDatabase.allSubscriptions() }.map(\.subscriptionID)
        for old in have where old.hasPrefix(Relay.legacyAlertSubscriptionPrefix) { _ = try await attempt { try await self.container.privateCloudDatabase.deleteSubscription(withID: old) } }
        if !have.contains(subscription.subscriptionID) { _ = try await attempt { try await self.container.privateCloudDatabase.save(subscription) } }
    }

    public func save(_ models: [any RelayModel]) async throws {
        try await ensureZone()
        for chunk in models.chunked(Relay.batch) {
            let records = chunk.map { $0.record(in: zone) }
            let results = try await attempt { try await self.container.privateCloudDatabase.modifyRecords(saving: records, deleting: [], savePolicy: .allKeys) }
            for case .failure(let error) in results.saveResults.values { throw RelayFailure(error) }
        }
    }

    public func delete(_ names: [String]) async throws {
        try await ensureZone()
        for chunk in names.chunked(Relay.batch) {
            let results = try await attempt { try await self.container.privateCloudDatabase.modifyRecords(saving: [], deleting: chunk.map { CKRecord.ID(recordName: $0, zoneID: self.zone) }) }
            for case .failure(let error) in results.deleteResults.values where (error as? CKError)?.code != .unknownItem { throw RelayFailure(error) }
        }
    }

    /// What changed since the last fetch, or everything when `everything` is set or the saved token has expired. Records of a type this build does not know are skipped.
    public func fetchChanges(everything: Bool = false) async throws -> RelayChanges {
        try await ensureZone()
        if everything { token = nil }
        do {
            return try await fetchPages()
        } catch RelayFailure.tokenExpired {
            token = nil
            return try await fetchPages()
        }
    }

    // MARK: Private

    /// The token moves only once every page has arrived, so a page that fails leaves the pages before it to be fetched again and not lost.
    private func fetchPages() async throws -> RelayChanges {
        var changes = RelayChanges()
        var next = token
        var more = true
        while more {
            let since = next
            let page = try await attempt { try await self.container.privateCloudDatabase.recordZoneChanges(inZoneWith: self.zone, since: since, resultsLimit: 200) }
            for case .success(let modification) in page.modificationResultsByID.values {
                if let item = RelayItem(modification.record) { changes.items.append(item) }
                else if RelayItem.legacy.contains(modification.record.recordType) { changes.legacy.append(modification.record.recordID.recordName) }
            }
            changes.deleted += page.deletions.map(\.recordID.recordName)
            next = page.changeToken
            more = page.moreComing
        }
        token = next
        return changes
    }

    private func ensureZone() async throws {
        guard !zoneReady else { return }
        _ = try await attempt { try await self.container.privateCloudDatabase.modifyRecordZones(saving: [CKRecordZone(zoneID: self.zone)], deleting: []) }
        zoneReady = true
    }

    /// Runs `body`, waiting out a short throttle once or twice. A longer wait is the caller's to schedule, so it comes back as `.retry`.
    private func attempt<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        var tries = 0
        while true {
            do {
                return try await body()
            } catch {
                let failure = RelayFailure(error)
                if failure == .zoneMissing { zoneReady = false }
                guard case .retry(let wait) = failure, wait <= 10, tries < 2 else { throw failure }
                tries += 1
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }
}

private extension Array {
    /// O(n); batches of at most `size`.
    func chunked(_ size: Int) -> [[Element]] { stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) } }
}
