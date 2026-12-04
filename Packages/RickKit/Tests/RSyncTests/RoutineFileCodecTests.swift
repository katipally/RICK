import CloudKit
import Foundation
import GRDB
import RStore
import Testing
@testable import RSync

struct RoutineFileCodecTests {
    private let created = Date(timeIntervalSince1970: 1_800_000_000)
    private let key = SyncKey(.routine, SyncName.routine("r1"))

    private func record(name: String = "Remote", definition: Int = 5_000, enabled: Int = 1, origin: String = "zzz-remote") -> CKRecord {
        let record = CKRecord(recordType: SyncType.routine.rawValue, recordID: key.recordID)
        record["name"] = name; record["prompt"] = "p"; record["scheduleJson"] = Data("{}".utf8); record["createdAt"] = created; record["updatedAt"] = created
        record["enabled"] = enabled; record["clocks"] = FieldClocks.encode(["definition": definition]); record["originDevice"] = origin
        return record
    }

    private func insertFileBacked(on device: Device, proposedAt: Date? = nil, handledAt: Date? = nil) async throws {
        let when = created
        try await device.database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at, file_path, file_hash, file_text, proposed_at, proposed_handled_at)
                VALUES ('r1', 'From file', 'p', '{}', 'run', 1, ?, ?, 'routines/from-file.md', 'abc', 'text', ?, ?)
                """, arguments: [when, when, proposedAt, handledAt])
        }
    }

    private func row(on device: Device) async throws -> Row? {
        let columns = try await device.database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM routines WHERE id = 'r1'").map { Dictionary(uniqueKeysWithValues: $0.map { ($0, $1) }) }
        }
        return columns.map { Row($0) }
    }

    @Test func theFileFieldsTravelWithTheRecord() async throws {
        let device = try Device()
        try await insertFileBacked(on: device, proposedAt: created.addingTimeInterval(5))
        let sent = try await device.encode(key, with: device.routines)
        #expect(sent["filePath"] as? String == "routines/from-file.md" && sent["fileHash"] as? String == "abc")
        #expect((sent["fileText"] as? Data).map { String(decoding: $0, as: UTF8.self) } == "text")
        #expect(sent["proposedAt"] as? Date == created.addingTimeInterval(5))
    }

    #if os(macOS)
    @Test func aPhoneCannotOverwriteAFileBackedDefinitionButTheSwitchStillFollows() async throws {
        let device = try Device()
        try await insertFileBacked(on: device)
        await device.coordinator.apply(modifications: [record(name: "Remote", definition: 5_000, enabled: 0)], deletions: [])
        let held = try #require(try await row(on: device))
        #expect(held["name"] as String == "From file" && held["prompt"] as String == "p" && held["file_path"] as String? == "routines/from-file.md")
        #expect(held["enabled"] as Bool == false)
    }

    @Test func aRecordNeverTakesTheFileFieldsFromICloudOnTheMac() async throws {
        let device = try Device()
        try await insertFileBacked(on: device)
        let remote = record()
        remote["filePath"] = "routines/elsewhere.md"; remote["fileHash"] = "zzz"; remote["fileText"] = Data("other".utf8); remote["proposalError"] = "nope"
        await device.coordinator.apply(modifications: [remote], deletions: [])
        let held = try #require(try await row(on: device))
        #expect(held["file_path"] as String? == "routines/from-file.md" && held["file_hash"] as String? == "abc" && held["file_text"] as String? == "text" && held["proposal_error"] as String? == nil)
    }

    @Test func aDeletionRecordLeavesAFileBackedRoutineAlone() async throws {
        let device = try Device()
        try await insertFileBacked(on: device)
        try await device.database.writer.write { try device.routines.remove(key, in: $0) }
        #expect(try await row(on: device) != nil)
        try await device.database.writer.write { try $0.execute(sql: "UPDATE routines SET file_path = NULL") }
        try await device.database.writer.write { try device.routines.remove(key, in: $0) }
        #expect(try await row(on: device) == nil)
    }

    @Test func theMacKeepsItsDefinitionWhenTheServerRecordIsNewer() async throws {
        let device = try Device()
        let local = record(name: "From file", definition: 1)
        local["fileHash"] = "abc"; local["enabled"] = 1
        let server = record(name: "Phone", definition: 9, enabled: 0)
        server["fileHash"] = "abc"
        let merged = device.routines.merge(local: local, server: server)
        #expect(merged["name"] as? String == "From file" && merged["fileHash"] as? String == "abc")
    }
    #endif

    @Test func theLaterProposalWinsOnBothSidesAndTheThreeFieldsTravelTogether() async throws {
        let device = try Device()
        let local = record(), server = record()
        local["proposedText"] = Data("new".utf8); local["proposedBase"] = "base-new"; local["proposedAt"] = created.addingTimeInterval(20)
        server["proposedText"] = Data("old".utf8); server["proposedBase"] = "base-old"; server["proposedAt"] = created.addingTimeInterval(10)
        let merged = device.routines.merge(local: local, server: server)
        #expect((merged["proposedText"] as? Data).map { String(decoding: $0, as: UTF8.self) } == "new" && merged["proposedBase"] as? String == "base-new")

        let older = record(), newer = record()
        older["proposedText"] = Data("old".utf8); older["proposedBase"] = "base-old"; older["proposedAt"] = created.addingTimeInterval(10)
        newer["proposedText"] = Data("new".utf8); newer["proposedBase"] = "base-new"; newer["proposedAt"] = created.addingTimeInterval(20)
        let kept = device.routines.merge(local: older, server: newer)
        #expect((kept["proposedText"] as? Data).map { String(decoding: $0, as: UTF8.self) } == "new" && kept["proposedAt"] as? Date == created.addingTimeInterval(20))
    }

    @Test func aProposalIsStoredOnlyWhenItIsNewerThanTheOneHeld() async throws {
        let device = try Device()
        try await insertFileBacked(on: device, proposedAt: created.addingTimeInterval(10), handledAt: created.addingTimeInterval(10))
        let older = record()
        older["proposedText"] = Data("stale".utf8); older["proposedBase"] = "b"; older["proposedAt"] = created.addingTimeInterval(5)
        await device.coordinator.apply(modifications: [older], deletions: [])
        #expect(try await row(on: device)?["proposed_text"] as String? == nil)
        let newer = record()
        newer["proposedText"] = Data("fresh".utf8); newer["proposedBase"] = "abc"; newer["proposedAt"] = created.addingTimeInterval(30)
        await device.coordinator.apply(modifications: [newer], deletions: [])
        let held = try #require(try await row(on: device))
        #expect(held["proposed_text"] as String? == "fresh" && held["proposed_base"] as String? == "abc")
    }

    @Test func onlyAnUnhandledProposalReachesTheMacHook() async throws {
        let seen = RunLog()
        let device = try Device()
        let codec = RoutineCodec(database: device.database, onScheduleChanged: {}, onRunRequested: { _ in }, onProposal: { seen.add($0) })
        try await insertFileBacked(on: device, proposedAt: created.addingTimeInterval(10), handledAt: nil)
        await codec.synced([key])
        #expect(seen.all == ["r1"])
        try await device.database.writer.write { try $0.execute(sql: "UPDATE routines SET proposed_handled_at = ?", arguments: [created.addingTimeInterval(10)]) }
        await codec.synced([key])
        #expect(seen.all == ["r1"])
    }
}
