import Foundation
import GRDB
import RStore
import RSync

/// One device at a time takes messages back from a thread (a rewind or a delete); answering never needs it, so both devices can answer in one thread at once. The lease is one compare-and-swap record per thread: the save that reaches iCloud first holds it,
/// and one whose holder died is taken over once it has expired. Nothing here runs on a timer, and a holder that never releases is out of the way after `WorkLimits.leaseTTL`.
public final class LeaseService: ThreadLeasing {
    private let sync: any Syncing
    private let database: RickDatabase
    private let deviceID: String
    private let deviceName: String
    private let now: @Sendable () -> Date

    private struct Held: Sendable { let holder: String, expiresAt: Date }

    public init(sync: any Syncing, database: RickDatabase, deviceID: String, deviceName: String, now: @escaping @Sendable () -> Date = { .now }) {
        self.sync = sync; self.database = database; self.deviceID = deviceID; self.deviceName = deviceName; self.now = now
    }

    /// Throws `heldElsewhere` while another device's lease is unexpired, and `needsICloud` when the save cannot reach iCloud. The Mac proceeds without a lease on the second (E9).
    public func acquire(segment: String) async throws -> ThreadLease {
        let stamp = now()
        if let other = try await foreign(segment, at: stamp) { throw ThreadLeaseError.heldElsewhere(deviceName: await name(of: other.holder)) }
        return try await claim(segment, token: UUID().uuidString, at: stamp)
    }

    public func renew(_ lease: ThreadLease) async throws -> ThreadLease {
        let stamp = now()
        let mine = try await database.reader.read { [deviceID] db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM lease WHERE segment = ? AND holder = ? AND token = ?)", arguments: [lease.segment, deviceID, lease.token])
        } ?? false
        guard mine else { throw ThreadLeaseError.heldElsewhere(deviceName: await owner(of: lease.segment)) }
        return try await claim(lease.segment, token: lease.token, at: stamp)
    }

    /// Best effort: the lease is marked expired and sent, so another device need not wait out the remaining time. A lease already taken over is left alone.
    public func release(_ lease: ThreadLease) async {
        let stamp = now()
        let released = (try? await database.writer.mappedWrite { [deviceID] db -> Bool in
            try db.execute(sql: "UPDATE lease SET expires_at = ? WHERE segment = ? AND holder = ? AND token = ?", arguments: [stamp, lease.segment, deviceID, lease.token])
            return db.changesCount == 1
        }) ?? false
        if released { await sync.enqueue([SyncKey(.lease, SyncName.lease(segment: lease.segment))]) }
    }

    /// Writes the row, then lets iCloud decide: only `.saved` means this device holds the lease.
    private func claim(_ segment: String, token: String, at stamp: Date, retrying: Bool = false) async throws -> ThreadLease {
        let expires = stamp.addingTimeInterval(WorkLimits.leaseTTL), holder = deviceID
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "INSERT OR REPLACE INTO lease (segment, holder, token, expires_at) VALUES (?, ?, ?, ?)", arguments: [segment, holder, token, expires])
        }
        let key = SyncKey(.lease, SyncName.lease(segment: segment))
        switch await sync.flush([key])[key] {
        case .saved:
            return ThreadLease(segment: segment, token: token, expiresAt: expires)
        case .conflict:
            await sync.fetchNow(.user)
            // A save also loses to a copy that is released or expired (the server tag moved on), and the sync engine has put the winner in the local row: only a live foreign holder refuses.
            if !retrying, try await foreign(segment, at: now()) == nil { return try await claim(segment, token: token, at: now(), retrying: true) }
            throw ThreadLeaseError.heldElsewhere(deviceName: await owner(of: segment))
        default:
            throw ThreadLeaseError.needsICloud
        }
    }

    private func foreign(_ segment: String, at stamp: Date) async throws -> Held? {
        try await database.reader.read { [deviceID] db in
            try Row.fetchOne(db, sql: "SELECT holder, expires_at FROM lease WHERE segment = ?", arguments: [segment])
                .map { Held(holder: $0["holder"], expiresAt: $0["expires_at"]) }
                .flatMap { $0.holder != deviceID && $0.expiresAt > stamp ? $0 : nil }
        }
    }

    /// After a lost save the local row can still read as this device's until the fetch lands, which is no answer to "who holds it".
    private func owner(of segment: String) async -> String {
        let holder = try? await database.reader.read { db in try String.fetchOne(db, sql: "SELECT holder FROM lease WHERE segment = ?", arguments: [segment]) }
        guard let holder, holder != deviceID else { return Self.someone }
        return await name(of: holder)
    }

    private func name(of device: String) async -> String {
        if device == deviceID { return deviceName }
        return (try? await database.reader.read { db in try String.fetchOne(db, sql: "SELECT name FROM presence WHERE device = ?", arguments: [device]) }) ?? Self.someone
    }

    private static let someone = String(localized: "another device", bundle: .module)
}
