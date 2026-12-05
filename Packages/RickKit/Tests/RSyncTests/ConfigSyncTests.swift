import CloudKit
import Foundation
import RHome
import RTestSupport
import Testing
@testable import RSync

struct ConfigSyncTests {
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
        for local in ["phone_enabled", "always_allow", "approval_mode", "stay_reachable", "lid_awake", "always_on"] { #expect(!RickSettings.syncedKeys.contains(local), "\(local)") }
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

