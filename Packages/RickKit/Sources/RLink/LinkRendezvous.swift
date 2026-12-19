import CloudKit
import Foundation
import RHome

/// How the phone and the Mac tell each other where they can be reached before they send each other packets: a `LinkOffer` from the phone, a `LinkAnswer` back, each one record per phone in
/// the `rick-link` zone of the private database. Plain `CKDatabase` calls and not the sync engine, as `BlobTransfer` does: these records live a minute, must not touch the local database,
/// and the phone needs the answer in seconds, which the engine's batching does not promise. Anyone who can write to this database is the person, so a record here is trusted as an
/// invitation only; the link handshake still has to pass. The punch details ride an encrypted field because they say where each side is.
actor LinkRendezvous {
    struct Offer: Sendable { let device: String; let info: PunchInfo }

    static let zoneName = "rick-link"
    /// A punch window is seconds long, so an offer nobody took in a minute is no use.
    static let lifetime: TimeInterval = 60
    /// Mac and phone clocks differ by seconds to minutes.
    private static let skew: TimeInterval = 120
    private static let offerPrefix = "offer.", answerPrefix = "answer.", endpointPrefix = "endpoint."

    private let container: @Sendable () -> CKContainer
    private let zone = CKRecordZone.ID(zoneName: LinkRendezvous.zoneName, ownerName: CKCurrentUserDefaultName)
    private var zoneReady = false
    private var token: CKServerChangeToken?

    /// No `CKContainer` exists until a call is made, and every call checks the entitlement first.
    init(containerID: String) { container = { CKContainer(identifier: containerID) } }

    private func requireCloudKit() throws {
        guard CloudKitEntitlement.isGranted else { throw LinkError.iCloud("this build has no CloudKit entitlement") }
    }

    private lazy var database = container().privateCloudDatabase

    // MARK: Phone

    /// Leaves the Mac `offer` and waits up to `timeout` for its answer, nil when none comes. Reads every `pollEvery`, since a push may be late or never arrive. Both records are deleted
    /// whichever way this ends. Throws when the offer cannot be saved.
    func meet(_ offer: PunchInfo, device: String, mac: String, timeout: Duration, pollEvery: Duration = .seconds(2)) async throws -> PunchInfo? {
        try requireCloudKit()
        let names = [Self.offerPrefix + device, Self.answerPrefix + device]
        defer { Task { await remove(names) } }
        try await save(record(named: names[0], mac: mac, device: device, info: offer))
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: pollEvery, tolerance: .milliseconds(500))
            if let found = try? await database.record(for: CKRecord.ID(recordName: names[1], zoneID: zone)), let answer = Self.info(of: found), answer.nonce == offer.nonce,
               found["macID"] as? String == mac { return answer }
        }
        return nil
    }

    /// Where `mac` can be dialed over the tailnet, nil when it published none or iCloud did not answer.
    func tailnetEndpoint(of mac: String) async -> HostPort? {
        guard (try? requireCloudKit()) != nil, let found = try? await cloud({ try await self.database.record(for: CKRecord.ID(recordName: Self.endpointPrefix + mac, zoneID: self.zone)) }),
              let json = found.encryptedValues["tailnet"] as? Data, let endpoint = try? Wire.decode(HostPort.self, from: json), Tailnet.contains(endpoint.octets), endpoint.port != 0 else { return nil }
        return endpoint
    }

    // MARK: Mac

    /// Leaves where this Mac can be dialed over the tailnet for its phones, or takes it away when `endpoint` is nil. The record has no expiry: it is replaced or removed as the address changes.
    func publishTailnet(_ endpoint: HostPort?, mac: String) async throws {
        try requireCloudKit()
        let id = CKRecord.ID(recordName: Self.endpointPrefix + mac, zoneID: zone)
        guard let endpoint else {
            _ = try await cloud { try await self.database.modifyRecords(saving: [], deleting: [id]) }
            return
        }
        let record = CKRecord(recordType: "LinkEndpoint", recordID: id)
        record.encryptedValues["tailnet"] = try Wire.encode(endpoint)
        try await save(record)
    }

    /// Offers addressed to `mac` that arrived since the last call, newest per phone. Reads the zone's changes with an in-memory token, so a call costs one request and no index is needed.
    /// The first call also deletes records long past their time that a phone that crashed left behind. A page that fails after earlier ones read ends the read there: those offers are returned and the token
    /// stays at the last page read, so the next call carries on from it. O(records changed).
    func offers(for mac: String) async throws -> [Offer] {
        try requireCloudKit()
        do { return try await read(for: mac) } catch let error as CKError where error.code == .changeTokenExpired {
            token = nil
            return try await read(for: mac)
        }
    }

    private func read(for mac: String) async throws -> [Offer] {
        try await ensureZone()
        let first = token == nil, now = Date()
        var found: [String: Offer] = [:], stale: [String] = []
        var more = true, pages = 0
        while more {
            do {
                let page = try await cloud { try await self.database.recordZoneChanges(inZoneWith: self.zone, since: self.token, resultsLimit: 50) }
                for case .success(let change) in page.modificationResultsByID.values {
                    let record = change.record
                    guard let expires = record["expiresAt"] as? Date else { continue }
                    if first, expires.addingTimeInterval(Self.skew) < now { stale.append(record.recordID.recordName) }
                    else if record.recordType == "LinkOffer", record["macID"] as? String == mac, expires.addingTimeInterval(Self.skew) > now, let device = record["deviceID"] as? String,
                            let info = Self.info(of: record) { found[device] = Offer(device: device, info: info) }
                }
                token = page.changeToken
                more = page.moreComing
                pages += 1
            } catch where pages > 0 && (error as? CKError)?.code != .changeTokenExpired { break }
        }
        if !stale.isEmpty { await remove(stale) }
        return Array(found.values)
    }

    func answer(_ info: PunchInfo, to device: String, from mac: String) async throws {
        try requireCloudKit()
        try await save(record(named: Self.answerPrefix + device, mac: mac, device: device, info: info))
    }

    // MARK: Records

    private func record(named name: String, mac: String, device: String, info: PunchInfo) -> CKRecord {
        let isOffer = name.hasPrefix(Self.offerPrefix), created = Date()
        let record = CKRecord(recordType: isOffer ? "LinkOffer" : "LinkAnswer", recordID: CKRecord.ID(recordName: name, zoneID: zone))
        record["macID"] = mac
        record["deviceID"] = device
        record["createdAt"] = created
        record["expiresAt"] = created.addingTimeInterval(Self.lifetime)
        record.encryptedValues["punch"] = (try? Wire.encode(info)) ?? Data()
        return record
    }

    private static func info(of record: CKRecord) -> PunchInfo? {
        guard let json = record.encryptedValues["punch"] as? Data, let info = try? Wire.decode(PunchInfo.self, from: json), info.isValid else { return nil }
        return info
    }

    private func save(_ record: CKRecord) async throws {
        try await ensureZone()
        let results = try await cloud { try await self.database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys) }
        for case .failure(let error) in results.saveResults.values { throw LinkError.iCloud(error.localizedDescription) }
    }

    private func remove(_ names: [String]) async {
        _ = try? await database.modifyRecords(saving: [], deleting: names.map { CKRecord.ID(recordName: $0, zoneID: zone) })
    }

    private func ensureZone() async throws {
        guard !zoneReady else { return }
        _ = try await cloud { try await self.database.modifyRecordZones(saving: [CKRecordZone(zoneID: self.zone)], deleting: []) }
        zoneReady = true
    }

    /// A CloudKit failure as the one error the rest of the link knows. A removed zone is made again on the next call.
    private func cloud<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            if (error as? CKError)?.code == .zoneNotFound || (error as? CKError)?.code == .userDeletedZone { zoneReady = false; token = nil }
            if error is CancellationError || (error as? CKError)?.code == .changeTokenExpired { throw error }
            throw LinkError.iCloud(error.localizedDescription)
        }
    }
}
