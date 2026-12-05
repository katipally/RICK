import CloudKit
import Foundation
import GRDB
import os
import RStore
import Testing
@testable import RSync

struct AgendaCodecTests {
    private let created = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ id: String, title: String, updated: TimeInterval, kind: String = "reminder", outcome: String? = nil) -> CKRecord {
        let record = CKRecord(recordType: SyncType.agenda.rawValue, recordID: SyncKey(.agenda, SyncName.agenda(id)).recordID)
        record["kind"] = kind; record["title"] = title; record["note"] = ""; record["cadenceJson"] = #"{"once":{"_0":1800003600}}"#; record["status"] = "open"
        record["createdAt"] = created; record["updatedAt"] = created.addingTimeInterval(updated); record["originDevice"] = "zzz-remote"
        if let outcome { record["outcome"] = outcome; record["costUsd"] = 0.25 }
        return record
    }

    private func row(_ id: String, on device: Device) async throws -> (title: String, outcome: String?)? {
        try await device.database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT title, outcome FROM agenda WHERE id = ?", arguments: [id]).map { ($0["title"], $0["outcome"]) }
        }
    }

    @Test func anItemFromICloudIsInsertedWithoutBeingSentBack() async throws {
        let device = try Device()
        await device.coordinator.apply(modifications: [record("a1", title: "Water plants", updated: 0, outcome: "noChange")], deletions: [])
        #expect(try await row("a1", on: device)?.title == "Water plants")
        #expect(try await row("a1", on: device)?.outcome == "noChange")
        #expect(try await device.queued(.agenda).isEmpty)
    }

    @Test func theCopyWithTheLaterUpdateWinsAndATieGoesToICloud() async throws {
        let device = try Device()
        await device.coordinator.apply(modifications: [record("a1", title: "First", updated: 10)], deletions: [])
        await device.coordinator.apply(modifications: [record("a1", title: "Older", updated: 5)], deletions: [])
        #expect(try await row("a1", on: device)?.title == "First")
        await device.coordinator.apply(modifications: [record("a1", title: "Same time", updated: 10)], deletions: [])
        #expect(try await row("a1", on: device)?.title == "Same time")
        await device.coordinator.apply(modifications: [record("a1", title: "Newer", updated: 20)], deletions: [])
        #expect(try await row("a1", on: device)?.title == "Newer")
    }

    @Test func whatARunProducedIsKeptOnTheMacAndTakenOnThePhone() async throws {
        let device = try Device()
        await device.coordinator.apply(modifications: [record("a1", title: "Price", updated: 0, kind: "watch", outcome: "noChange")], deletions: [])
        await device.coordinator.apply(modifications: [record("a1", title: "Price drop", updated: 10, kind: "watch", outcome: "done")], deletions: [])
        let held = try await row("a1", on: device)
        #expect(held?.title == "Price drop")
        #if os(macOS)
        #expect(held?.outcome == "noChange")
        #else
        #expect(held?.outcome == "done")
        #endif
    }

    @Test func aKindOrStatusThisVersionDoesNotKnowIsLeftOut() async throws {
        let device = try Device()
        let unknownStatus = record("a2", title: "Odd", updated: 0)
        unknownStatus["status"] = "archived"
        await device.coordinator.apply(modifications: [record("a1", title: "Goal", updated: 0, kind: "goal"), unknownStatus], deletions: [])
        #expect(try await row("a1", on: device) == nil)
        #expect(try await row("a2", on: device) == nil)
    }

    @Test func aDeleteFromICloudRemovesTheItemAndItsRuns() async throws {
        let device = try Device()
        let key = SyncKey(.agenda, SyncName.agenda("a1"))
        await device.coordinator.apply(modifications: [record("a1", title: "Price", updated: 0, kind: "watch")], deletions: [])
        try await device.database.writer.write { try $0.execute(sql: "INSERT INTO agenda_runs (item_id, slot_at, started_at, state) VALUES ('a1', ?, ?, 'finished')", arguments: [created, created]) }
        await device.coordinator.apply(modifications: [], deletions: [key.recordID])
        #expect(try await row("a1", on: device) == nil)
        #expect(try await device.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM agenda_runs") } == 0)
    }

    @Test func aLocalEditIsSentButTheCheckStateAloneIsNot() async throws {
        let device = try Device()
        let item = try await AgendaStore(writer: device.database.writer).add(AgendaDraft(kind: .reminder, title: "Call mom", cadence: .once(created.addingTimeInterval(3600))), now: created)
        let key = SyncKey(.agenda, SyncName.agenda(item.id))
        #expect(try await device.queued(.agenda) == [key.name])
        try await device.database.writer.write { db in
            try db.execute(sql: "DELETE FROM sync_outbox")
            try db.execute(sql: "UPDATE agenda SET check_state = 'etag-1' WHERE id = ?", arguments: [item.id])
        }
        #expect(try await device.queued(.agenda).isEmpty)
        let sent = try await device.encode(key, with: device.agenda)
        #expect(sent["title"] as? String == "Call mom" && sent["kind"] as? String == "reminder" && sent["costUsd"] as? Double == 0)
        #expect(sent["checkState"] == nil && sent["check_state"] == nil)
    }

    @Test func mergeTakesTheLaterItemAndTheMacKeepsItsResult() {
        let codec = AgendaCodec(onScheduleChanged: {})
        let merged = codec.merge(local: record("a1", title: "Local", updated: 20, outcome: "progress"), server: record("a1", title: "Server", updated: 10, outcome: "done"))
        #expect(merged.string("title") == "Local")
        #if os(macOS)
        #expect(merged.string("outcome") == "progress")
        #else
        #expect(merged.string("outcome") == "done")
        #endif
        let older = codec.merge(local: record("a1", title: "Local", updated: 5), server: record("a1", title: "Server", updated: 10))
        #expect(older.string("title") == "Server")
    }

    @Test func onlyAnAgendaChangeAsksForANewPlan() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let codec = AgendaCodec(onScheduleChanged: { calls.withLock { $0 += 1 } })
        await codec.synced([SyncKey(.segment, SyncName.segment("s1"))])
        #expect(calls.withLock { $0 } == 0)
        await codec.synced([SyncKey(.agenda, SyncName.agenda("a1")), SyncKey(.segment, SyncName.segment("s1"))])
        #expect(calls.withLock { $0 } == 1)
    }
}
