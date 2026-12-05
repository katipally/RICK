import CloudKit
import Foundation
import GRDB
import os
import RStore
import RSync
import Testing
@testable import RPhone

struct PhonePresenceTests {
    private let beat = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func presenceRoundTripsEveryFieldThroughItsRecord() async throws {
        let mac = try RickDatabase.inMemory(), phone = try RickDatabase.inMemory()
        let key = SyncKey(.presence, SyncName.presence(device: "mac-1"))
        try await mac.writer.write { db in
            try db.execute(sql: "INSERT INTO presence (device, name, platform, state, plugged, holding, low_power, lid_helper, stay_reachable, lid_awake, lid_wanted, hold_release, active_task, heartbeat_at, app_version, hold_reason, hold_until, learned_through) VALUES ('mac-1', 'Studio', 'mac', 'online', 1, 1, 1, 1, 1, 1, 1, 'lid_on_battery', 'Tidy downloads', ?, '1.0', 'Tidy downloads', ?, ?)", arguments: [beat, beat.addingTimeInterval(600), beat.addingTimeInterval(-60)])
        }
        let record = CKRecord(recordType: SyncType.presence.rawValue, recordID: key.recordID)
        #expect(try await mac.writer.write { try PresenceCodec(device: "mac-1").encode(key, into: record, in: $0) } == .send)
        #expect(try await phone.writer.write { try PresenceCodec(device: "phone-1").apply(record, in: $0) } == .applied(touched: ["mac-1"]))
        let row = try #require(try await phone.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM presence WHERE device = 'mac-1'").map { r in Dictionary(uniqueKeysWithValues: r.columnNames.map { ($0, r[$0] as DatabaseValue) }) }
        })
        for column in ["plugged", "holding", "low_power", "lid_helper", "stay_reachable", "lid_awake", "lid_wanted"] { #expect(row[column] == true.databaseValue, "\(column)") }
        #expect(row["hold_release"] == "lid_on_battery".databaseValue && row["hold_reason"] == "Tidy downloads".databaseValue)
        #expect(row["hold_until"] == beat.addingTimeInterval(600).databaseValue && row["learned_through"] == beat.addingTimeInterval(-60).databaseValue)
        #expect(row["name"] == "Studio".databaseValue && row["active_task"] == "Tidy downloads".databaseValue && row["app_version"] == "1.0".databaseValue)
        #expect(row["heartbeat_at"] == beat.databaseValue)
    }

    @Test func twoPreferenceChangesBeforeASendBothSurvive() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let client = MacWorkClient(sync: sync, database: database, deviceID: "phone-1", now: { Date(timeIntervalSince1970: 1_800_000_000) })
        try await client.setPreference(mac: "mac-1", stayReachable: true, lidAwake: nil)
        try await client.setPreference(mac: "mac-1", stayReachable: nil, lidAwake: true)
        let data = try #require(try await database.reader.read { try Data.fetchOne($0, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [MacPreferenceDraft.stateKey("mac-1")]) })
        let draft = try JSONDecoder().decode(MacPreferenceDraft.self, from: data)
        #expect(draft.stayReachable == true && draft.lidAwake == true)
        try await client.setPreference(mac: "mac-1", stayReachable: false, lidAwake: nil)
        let latest = try #require(try await database.reader.read { try Data.fetchOne($0, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [MacPreferenceDraft.stateKey("mac-1")]) })
        let next = try JSONDecoder().decode(MacPreferenceDraft.self, from: latest)
        #expect(next.stayReachable == false && next.lidAwake == true)
    }

    @Test func aKeepAwakeRequestCarriesUntilItEnds() async throws {
        let database = try RickDatabase.inMemory()
        let start = Date(timeIntervalSince1970: 1_800_000_000), clock = OSAllocatedUnfairLock(initialState: start)
        let client = MacWorkClient(sync: FakeSync(), database: database, deviceID: "phone-1", now: { clock.withLock { $0 } })
        func draft() async throws -> MacPreferenceDraft {
            let data = try #require(try await database.reader.read { try Data.fetchOne($0, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [MacPreferenceDraft.stateKey("mac-1")]) })
            return try JSONDecoder().decode(MacPreferenceDraft.self, from: data)
        }
        let until = start.addingTimeInterval(3_600)
        try await client.setPreference(mac: "mac-1", stayReachable: nil, lidAwake: nil, awakeUntil: until)
        try await client.setPreference(mac: "mac-1", stayReachable: true, lidAwake: nil)
        #expect(try await draft().awakeUntil == until)
        clock.withLock { $0 = until.addingTimeInterval(1) }
        try await client.setPreference(mac: "mac-1", stayReachable: false, lidAwake: nil)
        #expect(try await draft().awakeUntil == nil)
    }
}
