import CloudKit
import Foundation
import GRDB
import os
import RSync
import RStore
import Testing
@testable import RPhone

private final class Applied: SettingsApplying, @unchecked Sendable {
    private let seen = OSAllocatedUnfairLock(initialState: [ConnectionChange]())
    var changes: [ConnectionChange] { seen.withLock { $0 } }
    func applyMacPreference(stayReachable: Bool?, lidAwake: Bool?, awakeUntil: Date?) async {}
    func applyConnections(_ changes: [ConnectionChange]) async { seen.withLock { $0 += changes } }

    /// The codec hands the changes over on its own task.
    func settled(count: Int) async -> [ConnectionChange] {
        for _ in 0..<200 where changes.count < count { try? await Task.sleep(for: .milliseconds(10)) }
        return changes
    }
}

struct ConnectionsTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let sample = ConnectionsSnapshot(
        servers: [.init(name: "linear", transport: "http", account: "Work", host: "mcp.linear.app", enabled: true, status: .needsSignIn), .init(name: "files", transport: "stdio", enabled: false, status: .untested)],
        skills: [.init(name: "triage", summary: "Sort the inbox", enabled: false, needs: [.init(server: "linear", state: .disabled)])],
        appControl: true, safari: false, updatedAt: Date(timeIntervalSince1970: 1_800_000_000))

    private func draft(_ items: [String: (Bool, TimeInterval)]) -> ConnectionsRequestDraft {
        ConnectionsRequestDraft(items: items.mapValues { .init(enabled: $0.0, at: start.addingTimeInterval($0.1)) })
    }

    @Test func aSnapshotRoundTripsThroughItsRecordAndNeverCarriesAConfigurationField() async throws {
        let mac = try RickDatabase.inMemory(), phone = try RickDatabase.inMemory()
        let key = SyncKey(.connectionsSnapshot, SyncName.connectionsSnapshot(device: "mac-1"))
        let payload = try JSONEncoder().encode(sample)
        try await mac.writer.write { try $0.execute(sql: "INSERT INTO mac_connections (device, payload) VALUES ('mac-1', ?)", arguments: [payload]) }
        let record = CKRecord(recordType: SyncType.connectionsSnapshot.rawValue, recordID: key.recordID)
        #expect(try await mac.writer.write { try ConnectionsSnapshotCodec(device: "mac-1").encode(key, into: record, in: $0) } == .send)
        #expect(try await phone.writer.write { try ConnectionsSnapshotCodec(device: "phone-1").apply(record, in: $0) } == .applied(touched: ["mac-1"]))
        let stored = try #require(try await phone.reader.read { try Data.fetchOne($0, sql: "SELECT payload FROM mac_connections WHERE device = 'mac-1'") })
        #expect(try JSONDecoder().decode(ConnectionsSnapshot.self, from: stored) == sample)
        let text = String(decoding: stored, as: UTF8.self)
        for field in ["command", "args", "env", "headers", "url", "token", "clientID", "clientSecret"] { #expect(!text.contains("\"\(field)\""), "\(field)") }
    }

    @Test func aSnapshotThatCannotBeReadOrIsThisDevicesOwnLeavesTheStoredOneAlone() async throws {
        let database = try RickDatabase.inMemory()
        let key = SyncKey(.connectionsSnapshot, SyncName.connectionsSnapshot(device: "mac-1"))
        let record = CKRecord(recordType: SyncType.connectionsSnapshot.rawValue, recordID: key.recordID)
        record["payload"] = Data("not json".utf8)
        #expect(try await database.writer.write { try ConnectionsSnapshotCodec(device: "phone-1").apply(record, in: $0) } == .ignored)
        record["payload"] = try JSONEncoder().encode(sample)
        #expect(try await database.writer.write { try ConnectionsSnapshotCodec(device: "mac-1").apply(record, in: $0) } == .ignored)
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM mac_connections") } == 0)
    }

    @Test func onlyAnEntryNewerThanTheLastAppliedAndStillFreshIsApplied() {
        let now = start.addingTimeInterval(600)
        let sent = draft(["mcp:linear": (true, 500), "skill:triage": (false, 100), "mcp:files": (false, -WorkLimits.connectionRequestWindow), "bogus": (true, 590), "tool:x": (true, 590)])
        let applied = sent.changes(since: draft(["skill:triage": (true, 100)]), now: now)
        #expect(applied == [ConnectionChange(kind: .mcp, id: "linear", enabled: true)], "triage was applied already, files is past the window and the other two are not items")
        #expect(sent.changes(since: sent, now: now).isEmpty, "a refetch of the same request changes nothing")
    }

    @Test func aNameWithAColonKeepsItsWholeId() {
        let applied = draft(["skill:a:b": (true, 10)]).changes(since: ConnectionsRequestDraft(), now: start.addingTimeInterval(20))
        #expect(applied == [ConnectionChange(kind: .skill, id: "a:b", enabled: true)])
    }

    @Test func theLaterChoiceForAnItemWinsWhenTwoDraftsMerge() {
        let merged = draft(["mcp:a": (true, 10), "mcp:b": (true, 10)]).merged(with: draft(["mcp:a": (false, 20), "mcp:b": (false, 5), "skill:c": (true, 1)]))
        #expect(merged.items["mcp:a"]?.enabled == false && merged.items["mcp:b"]?.enabled == true && merged.items["skill:c"]?.enabled == true)
    }

    @Test func aPhoneChoiceTravelsToTheMacWhichAppliesItOnce() async throws {
        let phone = try RickDatabase.inMemory(), mac = try RickDatabase.inMemory(), sync = FakeSync()
        let client = MacWorkClient(sync: sync, database: phone, deviceID: "phone-1")
        try await client.setConnection(mac: "mac-1", kind: .mcp, id: "linear", enabled: true)
        try await client.setConnection(mac: "mac-1", kind: .skill, id: "triage", enabled: false)
        try await client.setConnection(mac: "mac-1", kind: .mcp, id: "linear", enabled: false)
        #expect(sync.enqueuedKeys.allSatisfy { $0 == SyncKey(.connectionsRequest, SyncName.connectionsRequest(device: "mac-1")) } && sync.enqueuedKeys.count == 3)

        let key = SyncKey(.connectionsRequest, SyncName.connectionsRequest(device: "mac-1"))
        let record = CKRecord(recordType: SyncType.connectionsRequest.rawValue, recordID: key.recordID)
        #expect(try await phone.writer.write { try ConnectionsRequestCodec(device: "phone-1", settings: nil).encode(key, into: record, in: $0) } == .send)

        let applier = Applied(), codec = ConnectionsRequestCodec(device: "mac-1", settings: applier)
        #expect(try await mac.writer.write { try codec.apply(record, in: $0) } == .applied(touched: ["mac-1"]))
        let applied = await applier.settled(count: 2)
        #expect(Set(applied.map(\.id)) == ["linear", "triage"] && applied.count == 2)
        #expect(applied.first { $0.id == "linear" }?.enabled == false, "the later choice for the server wins")
        #expect(try await mac.writer.write { try codec.apply(record, in: $0) } == .ignored, "the same record again applies nothing")
        #expect(try await phone.writer.write { try ConnectionsRequestCodec(device: "phone-1", settings: nil).apply(record, in: $0) } == .ignored, "a phone never applies a request")
    }

    @Test func aRequestFromBeforeTheWindowIsNotApplied() async throws {
        let phone = try RickDatabase.inMemory(), mac = try RickDatabase.inMemory()
        let old = Date.now.addingTimeInterval(-WorkLimits.connectionRequestWindow - 60)
        try await MacWorkClient(sync: FakeSync(), database: phone, deviceID: "phone-1", now: { old }).setConnection(mac: "mac-1", kind: .skill, id: "triage", enabled: true)
        let key = SyncKey(.connectionsRequest, SyncName.connectionsRequest(device: "mac-1"))
        let record = CKRecord(recordType: SyncType.connectionsRequest.rawValue, recordID: key.recordID)
        _ = try await phone.writer.write { try ConnectionsRequestCodec(device: "phone-1", settings: nil).encode(key, into: record, in: $0) }
        let applier = Applied()
        #expect(try await mac.writer.write { try ConnectionsRequestCodec(device: "mac-1", settings: applier).apply(record, in: $0) } == .ignored)
        #expect(applier.changes.isEmpty)
    }

    @Test func aConflictOnTheRequestRecordKeepsBothSidesChoices() throws {
        let key = SyncKey(.connectionsRequest, SyncName.connectionsRequest(device: "mac-1"))
        func record(_ items: [String: (Bool, TimeInterval)]) throws -> CKRecord {
            let record = CKRecord(recordType: SyncType.connectionsRequest.rawValue, recordID: key.recordID)
            record["payload"] = try JSONEncoder().encode(draft(items))
            return record
        }
        let merged = try ConnectionsRequestCodec(device: "phone-1", settings: nil).merge(local: record(["mcp:a": (false, 20)]), server: record(["mcp:a": (true, 10), "skill:b": (true, 10)]))
        let items = try JSONDecoder().decode(ConnectionsRequestDraft.self, from: try #require(merged["payload"] as? Data)).items
        #expect(items["mcp:a"]?.enabled == false && items["skill:b"]?.enabled == true)
    }

    @Test func theMacWritesNothingUntilAnIPhoneHasBeenSeenAndThenOnlyWhenTheSnapshotChanged() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let shown = OSAllocatedUnfairLock(initialState: sample)
        let publisher = ConnectionsPublisher(sync: sync, database: database, device: "mac-1", read: { shown.withLock { $0 } }, now: { Date.now })
        await publisher.publish()
        #expect(sync.enqueuedKeys.isEmpty, "no iPhone has been seen")

        try await database.writer.write { try $0.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at) VALUES ('phone-1', 'iPhone', 'ios', 'online', ?)", arguments: [Date.now]) }
        await publisher.publish()
        let key = SyncKey(.connectionsSnapshot, SyncName.connectionsSnapshot(device: "mac-1"))
        #expect(sync.enqueuedKeys == [key])
        await publisher.publish()
        #expect(sync.enqueuedKeys == [key], "nothing moved")

        shown.withLock { $0.servers[1].enabled = true }
        await publisher.publish()
        #expect(sync.enqueuedKeys == [key, key])
        let stored = try #require(try await database.reader.read { try Data.fetchOne($0, sql: "SELECT payload FROM mac_connections WHERE device = 'mac-1'") })
        #expect(try JSONDecoder().decode(ConnectionsSnapshot.self, from: stored).servers[1].enabled == true)

        let restarted = ConnectionsPublisher(sync: sync, database: database, device: "mac-1", read: { shown.withLock { $0 } }, now: { Date.now })
        await restarted.publish()
        #expect(sync.enqueuedKeys.count == 2, "a relaunch with the same state writes nothing")
    }

    @Test func aMacsSnapshotAndRequestDraftGoWithItsStalePresence() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at) VALUES ('old-mac', 'Mac', 'mac', 'quit', ?)", arguments: [now.addingTimeInterval(-91 * 86_400)])
            try db.execute(sql: "INSERT INTO mac_connections (device, payload) VALUES ('old-mac', ?)", arguments: [try JSONEncoder().encode(sample)])
            try db.execute(sql: "INSERT INTO sync_state (key, value) VALUES (?, ?)", arguments: [ConnectionsRequestDraft.stateKey("old-mac"), try JSONEncoder().encode(ConnectionsRequestDraft())])
        }
        await WorkPruning.run(database: database, sync: sync, now: now)
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM mac_connections") } == 0)
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_state WHERE key = ?", arguments: [ConnectionsRequestDraft.stateKey("old-mac")]) } == 0)
        #expect(sync.enqueuedKeys.contains(SyncKey(.connectionsSnapshot, SyncName.connectionsSnapshot(device: "old-mac"))))
    }
}
