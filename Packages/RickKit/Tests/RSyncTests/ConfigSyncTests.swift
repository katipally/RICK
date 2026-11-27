import CloudKit
import Foundation
import GRDB
import os
import RHome
import RStore
import RTestSupport
import Testing
@testable import RSync

struct ConfigSyncTests {
    private let created = Date(timeIntervalSince1970: 1_800_000_000)

    private func insertRoutine(_ id: String, name: String, on device: Device) async throws {
        let when = created
        try await device.database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at) VALUES (?, ?, 'p', '{}', 'run', 1, ?, ?)
                """, arguments: [id, name, when, when])
        }
    }

    private func routineRecord(_ id: String, name: String, definition: Int, origin: String = "zzz-remote") -> CKRecord {
        let record = CKRecord(recordType: SyncType.routine.rawValue, recordID: SyncKey(.routine, SyncName.routine(id)).recordID)
        record["name"] = name; record["prompt"] = "p"; record["scheduleJson"] = Data("{}".utf8); record["createdAt"] = created; record["updatedAt"] = created
        record["clocks"] = FieldClocks.encode(["definition": definition]); record["originDevice"] = origin
        return record
    }

    private func name(of id: String, on device: Device) async throws -> String? {
        try await device.database.reader.read { try String.fetchOne($0, sql: "SELECT name FROM routines WHERE id = ?", arguments: [id]) }
    }

    @Test func aRoutineIsAppliedBeforeItsRunsEvenWhenTheRunComesFirst() async throws {
        let device = try Device()
        let run = CKRecord(recordType: SyncType.routineRun.rawValue, recordID: SyncKey(.routineRun, SyncName.routineRun(routine: "r1", slot: created)).recordID)
        run["slotAt"] = created; run["startedAt"] = created; run["kind"] = "ran"; run["note"] = ""
        await device.coordinator.apply(modifications: [run, routineRecord("r1", name: "Water plants", definition: 5)], deletions: [])
        #expect(try await name(of: "r1", on: device) == "Water plants")
        #expect(try await device.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM routine_runs WHERE routine_id = 'r1'") } == 1)
    }

    @Test func onlyAnEditToTheDefinitionMovesTheDefinitionClock() async throws {
        let device = try Device()
        try await insertRoutine("r1", name: "Water plants", on: device)
        let key = SyncKey(.routine, SyncName.routine("r1"))
        try await device.database.writer.write { db in
            try db.execute(sql: "UPDATE routines SET updated_at = CURRENT_TIMESTAMP, next_at = CURRENT_TIMESTAMP, status = 'open', notified_at = CURRENT_TIMESTAMP, run_handled_at = CURRENT_TIMESTAMP")
        }
        #expect(try await device.clocks(key)["definition"] == nil, "Mac bookkeeping is not an edit")
        try await device.database.writer.write { try $0.execute(sql: "UPDATE routines SET name = 'Water the plants'") }
        #expect((try await device.clocks(key)["definition"] ?? 0) > 0)
        #expect(try await device.queued(.routine).contains(key.name))
    }

    @Test func theRoutineDefinitionWithTheLargerClockWinsAndALaterApplyOfTheOlderOneDoesNot() async throws {
        let device = try Device()
        try await insertRoutine("r1", name: "Local", on: device)
        let key = SyncKey(.routine, SyncName.routine("r1"))
        try await device.database.writer.write { try SyncStore.setClocks(["definition": 1_000], of: key, in: $0) }
        await device.coordinator.apply(modifications: [routineRecord("r1", name: "Older remote", definition: 900)], deletions: [])
        #expect(try await name(of: "r1", on: device) == "Local")
        await device.coordinator.apply(modifications: [routineRecord("r1", name: "Newer remote", definition: 2_000)], deletions: [])
        #expect(try await name(of: "r1", on: device) == "Newer remote")
        #expect(try await device.clocks(key)["definition"] == 2_000)
        await device.coordinator.apply(modifications: [routineRecord("r1", name: "Stale again", definition: 1_500)], deletions: [])
        #expect(try await name(of: "r1", on: device) == "Newer remote")
    }

    @Test func aTieOnTheDefinitionClockGoesToTheLargerDeviceId() async throws {
        let device = try Device()
        try await insertRoutine("r1", name: "Local", on: device)
        try await device.database.writer.write { try SyncStore.setClocks(["definition": 1_000], of: SyncKey(.routine, SyncName.routine("r1")), in: $0) }
        await device.coordinator.apply(modifications: [routineRecord("r1", name: "Lower id", definition: 1_000, origin: "")], deletions: [])
        #expect(try await name(of: "r1", on: device) == "Local")
        await device.coordinator.apply(modifications: [routineRecord("r1", name: "Higher id", definition: 1_000, origin: "\u{10FFFF}")], deletions: [])
        #expect(try await name(of: "r1", on: device) == "Higher id")
    }

    #if os(macOS)
    @Test func theMacKeepsWhatItComputesAndTakesTheDefinitionFromICloud() async throws {
        let device = try Device()
        try await insertRoutine("r1", name: "Local", on: device)
        let record = routineRecord("r1", name: "Remote", definition: 5_000)
        record["status"] = "done"; record["nextAt"] = created.addingTimeInterval(999)
        await device.coordinator.apply(modifications: [record], deletions: [])
        let row = try await device.database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT name, status, next_at FROM routines WHERE id = 'r1'").map { ($0["name"] as String, $0["status"] as String, $0["next_at"] as Date?) }
        }
        #expect(row?.0 == "Remote" && row?.1 == "open" && row?.2 == nil)
    }
    #endif

    @Test func aPhoneRunRequestStartsTheRunOnceAndBothSidesKeepTheLaterRequest() async throws {
        let started = RunLog()
        let device = try Device(runRequested: { started.add($0) })
        await device.coordinator.addSink(device.routines)
        try await insertRoutine("r1", name: "Local", on: device)
        let record = routineRecord("r1", name: "Local", definition: 0)
        record["runRequestedAt"] = created.addingTimeInterval(10)
        await device.coordinator.apply(modifications: [record], deletions: [])
        #expect(started.all == ["r1"])
        let older = routineRecord("r1", name: "Local", definition: 0)
        older["runRequestedAt"] = created.addingTimeInterval(5)
        await device.coordinator.apply(modifications: [older], deletions: [])
        let kept = try await device.database.reader.read { try Date.fetchOne($0, sql: "SELECT run_requested_at FROM routines WHERE id = 'r1'") }
        #expect(kept == created.addingTimeInterval(10))
    }

    @MainActor @Test func settingsSyncOnlyTheListedKeysAndNeverTheDeviceLocalOnes() async throws {
        let device = try Device()
        let file = ConfigFile(url: TestScratch.url("settings-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try file.update { $0.customInstructions = "Be brief."; $0.phoneEnabled = true; $0.alwaysAllow = ["files.read"] }
        let codec = SettingsCodec(database: device.database, settings: file)
        await codec.sync.captureEdits()
        let record = try await device.encode(SyncKey(.settings, SyncName.settings), with: codec)
        let wire = try #require(record["values"] as? Data)
        let values = try #require(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(Set(values.keys).isSubset(of: Set(RickSettings.syncedKeys)))
        #expect(values["custom_instructions"] as? String == "Be brief.")
        for local in ["phone_enabled", "always_allow", "sensitive_apps", "approval_mode", "stay_reachable", "lid_awake"] { #expect(!RickSettings.syncedKeys.contains(local), "\(local)") }
        #expect(try await device.queued(.settings) == [SyncName.settings])
    }

    @MainActor @Test func twoDevicesEditingDifferentSettingsBothKeepTheirs() async throws {
        let file = ConfigFile(url: TestScratch.url("settings-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        let device = try Device(extra: { [SettingsCodec(database: $0, settings: file)] })
        let key = SyncKey(.settings, SyncName.settings)
        try await device.database.writer.write { try SyncStore.setClocks(["custom_instructions": 5_000], of: key, in: $0) }
        let remote = CKRecord(recordType: SyncType.settings.rawValue, recordID: key.recordID)
        remote["values"] = Data(#"{"custom_instructions":"Remote words","model":"remote-model"}"#.utf8)
        remote["clocks"] = FieldClocks.encode(["custom_instructions": 4_000, "model": 6_000]); remote["originDevice"] = "zzz-remote"
        await device.coordinator.apply(modifications: [remote], deletions: [])
        let pending = try await device.database.reader.read { try SettingsSync.load("settings_pending", in: $0) }
        #expect(pending == ["model": "\"remote-model\""], "the older remote custom_instructions loses, the newer model wins")
        #expect(try await device.clocks(key) == ["custom_instructions": 5_000, "model": 6_000])
    }

    @Test func aRecordOverTheSizeLimitLeavesItsBigFieldAsAnAssetAndComesBack() throws {
        let directory = TestScratch.url("spill-\(UUID().uuidString)")
        let key = SyncKey(.message, SyncName.message("big"))
        let big = Data(repeating: 0x61, count: 700_000)
        let record = CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
        record["content"] = big
        let spilled = try SyncAssets.spill(record, type: .message, force: false, in: directory)
        let file = try #require(spilled)
        #expect((record["content"] as? Data)?.isEmpty == true && record["contentAsset"] is CKAsset)
        try SyncAssets.fill(record, type: .message)
        #expect(record["content"] as? Data == big)
        try? FileManager.default.removeItem(at: file)

        let small = CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
        small["content"] = Data(repeating: 0x61, count: 1_000)
        #expect(try SyncAssets.spill(small, type: .message, force: false, in: directory) == nil)
        #expect(try SyncAssets.spill(small, type: .message, force: true, in: directory) != nil, "a record CloudKit refused is sent as an asset whatever its size")
        let counted = CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
        counted["content"] = Data(repeating: 0x61, count: 300_000); counted["context"] = Data(repeating: 0x62, count: 301_000)
        #expect(try SyncAssets.spill(counted, type: .message, force: false, in: directory) != nil, "context counts toward the limit with the content")
    }
}

/// Collects the routine ids the Mac was told to run.
final class RunLog: Sendable {
    private let ids = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ id: String) { ids.withLock { $0.append(id) } }
    var all: [String] { ids.withLock { $0 } }
}
