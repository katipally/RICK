import Foundation
import GRDB
import RSync
import RStore
import Testing
@testable import RPhone

struct LeaseServiceTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func service(_ database: RickDatabase, _ sync: FakeSync, device: String, at time: Date) -> LeaseService {
        LeaseService(sync: sync, database: database, deviceID: device, deviceName: device.uppercased(), now: { time })
    }

    private func holder(of segment: String, in database: RickDatabase) async throws -> String? {
        try await database.reader.read { try String.fetchOne($0, sql: "SELECT holder FROM lease WHERE segment = ?", arguments: [segment]) }
    }

    @Test func acquiringSendsTheLeaseAtOnceAndHoldsItForTheTTL() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let lease = try await service(database, sync, device: "phone", at: start).acquire(segment: "s1")
        #expect(lease.expiresAt == start.addingTimeInterval(WorkLimits.leaseTTL))
        #expect(sync.flushedBatches == [[SyncKey(.lease, SyncName.lease(segment: "s1"))]])
        #expect(try await holder(of: "s1", in: database) == "phone")
    }

    @Test func aSecondDeviceIsRefusedUntilTheLeaseExpires() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        _ = try await service(database, sync, device: "phone", at: start).acquire(segment: "s1")
        let later = service(database, sync, device: "mac", at: start.addingTimeInterval(WorkLimits.leaseTTL - 1))
        await #expect(throws: ThreadLeaseError.heldElsewhere(deviceName: "another device")) { try await later.acquire(segment: "s1") }
        let expired = try await service(database, sync, device: "mac", at: start.addingTimeInterval(WorkLimits.leaseTTL + 1)).acquire(segment: "s1")
        #expect(expired.segment == "s1")
        #expect(try await holder(of: "s1", in: database) == "mac")
    }

    @Test func aRefusalNamesTheHoldingDeviceWhenItsPresenceIsKnown() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        try await database.writer.write { try $0.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at) VALUES ('phone', 'Ada''s iPhone', 'ios', 'online', ?)", arguments: [Date(timeIntervalSince1970: 1_800_000_000)]) }
        _ = try await service(database, sync, device: "phone", at: start).acquire(segment: "s1")
        let mac = service(database, sync, device: "mac", at: start.addingTimeInterval(10))
        await #expect(throws: ThreadLeaseError.heldElsewhere(deviceName: "Ada's iPhone")) { try await mac.acquire(segment: "s1") }
    }

    @Test func aSaveThatLosesAtICloudMeansAnotherDeviceHoldsItAndTriggersAFetch() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync(answer: .conflict)
        await #expect(throws: ThreadLeaseError.self) { try await service(database, sync, device: "phone", at: start).acquire(segment: "s1") }
        #expect(sync.fetchReasons.count == 1)
    }

    @Test func withoutICloudTheLeaseCannotBeHeld() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync(answer: .failed("offline"))
        await #expect(throws: ThreadLeaseError.needsICloud) { try await service(database, sync, device: "phone", at: start).acquire(segment: "s1") }
    }

    @Test func renewingKeepsTheTokenAndMovesTheExpiryButAForeignTokenIsRefused() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let lease = try await service(database, sync, device: "phone", at: start).acquire(segment: "s1")
        let renewed = try await service(database, sync, device: "phone", at: start.addingTimeInterval(30)).renew(lease)
        #expect(renewed.token == lease.token && renewed.expiresAt == start.addingTimeInterval(30 + WorkLimits.leaseTTL))
        let stolen = ThreadLease(segment: "s1", token: "not-mine", expiresAt: lease.expiresAt)
        await #expect(throws: ThreadLeaseError.self) { try await service(database, sync, device: "phone", at: start.addingTimeInterval(40)).renew(stolen) }
    }

    @Test func releasingExpiresTheLeaseNowAndQueuesItSoTheOtherDeviceNeedNotWait() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let phone = service(database, sync, device: "phone", at: start)
        let lease = try await phone.acquire(segment: "s1")
        await service(database, sync, device: "phone", at: start.addingTimeInterval(5)).release(lease)
        #expect(sync.enqueuedKeys == [SyncKey(.lease, SyncName.lease(segment: "s1"))])
        let taken = try await service(database, sync, device: "mac", at: start.addingTimeInterval(6)).acquire(segment: "s1")
        #expect(taken.segment == "s1")
    }

    @Test func releasingALeaseAlreadyTakenOverChangesNothing() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let lease = try await service(database, sync, device: "phone", at: start).acquire(segment: "s1")
        _ = try await service(database, sync, device: "mac", at: start.addingTimeInterval(WorkLimits.leaseTTL + 1)).acquire(segment: "s1")
        await service(database, sync, device: "phone", at: start.addingTimeInterval(WorkLimits.leaseTTL + 2)).release(lease)
        #expect(sync.enqueuedKeys.isEmpty)
        #expect(try await holder(of: "s1", in: database) == "mac")
    }
}
