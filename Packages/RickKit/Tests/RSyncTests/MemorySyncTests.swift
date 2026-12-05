import CloudKit
import Foundation
import GRDB
import RHome
import RStore
import RTestSupport
import Testing
@testable import RSync

struct MemorySyncTests {
    private let body = "---\nwritten: 2026-11-27T10:00:00Z\n---\nThe user likes tea.\n"

    private func device() throws -> (Device, URL) {
        let root = TestScratch.url("memory-root-\(UUID().uuidString)")
        let device = try Device(extra: { _ in [MemoryItemCodec(root: root, memory: MemoryStore(directory: root.appending(path: "memory"), embedder: nil))] })
        return (device, root)
    }

    private func record(_ name: String, body: String, archived: Bool = false, body clock: Int = 100) -> CKRecord {
        let record = CKRecord(recordType: SyncType.memoryItem.rawValue, recordID: SyncKey(.memoryItem, name).recordID)
        record["kind"] = "fact"; record["body"] = Data(body.utf8); record["archived"] = archived ? 1 : 0
        record["clocks"] = FieldClocks.encode(["body": clock, "archived": clock]); record["originDevice"] = "zzz-remote"
        return record
    }

    @Test func aRemoteMemoryIsWrittenWholeAndQueuesNothing() async throws {
        let (device, root) = try device()
        await device.coordinator.apply(modifications: [record("mem-tea", body: body)], deletions: [])
        let file = root.appending(path: "memory/tea.md")
        #expect(try Data(contentsOf: file) == Data(body.utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["tea.md"], "no temporary file is left beside it")
        #expect(try await device.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_file WHERE path = 'memory/tea.md'") } == 1, "the scan will not read it as a local edit")
        #expect(try await device.queued().isEmpty)
        #expect(try await device.clocks(SyncKey(.memoryItem, "mem-tea")) == ["body": 100, "archived": 100])
    }

    @Test func aRemoteDeletionRemovesTheFileAndForgetsItWithoutQueueingARecreate() async throws {
        let (device, root) = try device()
        let key = SyncKey(.memoryItem, "mem-tea")
        await device.coordinator.apply(modifications: [record("mem-tea", body: body)], deletions: [])
        await device.coordinator.apply(modifications: [], deletions: [key.recordID])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "memory/tea.md").path))
        #expect(try await device.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_file") } == 0)
        #expect(try await device.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_record WHERE record_name = 'mem-tea'") } == 0)
        #expect(try await device.queued().isEmpty)
    }

    @Test func anArchivedRemoteMovesTheFileToTheArchiveFolder() async throws {
        let (device, root) = try device()
        await device.coordinator.apply(modifications: [record("mem-tea", body: body)], deletions: [])
        await device.coordinator.apply(modifications: [record("mem-tea", body: body, archived: true, body: 200)], deletions: [])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "memory/tea.md").path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "memory/archive/tea.md").path))
    }

    @Test func aLocalBodyWithALaterClockSurvivesAnOlderRemoteBody() async throws {
        let (device, root) = try device()
        await device.coordinator.apply(modifications: [record("mem-tea", body: body, body: 500)], deletions: [])
        await device.coordinator.apply(modifications: [record("mem-tea", body: "---\nwritten: 2026-11-26T10:00:00Z\n---\nOlder.\n", body: 100)], deletions: [])
        #expect(try String(contentsOf: root.appending(path: "memory/tea.md"), encoding: .utf8) == body)
    }

    @Test func aRecordNameThatCouldLeaveTheMemoryFolderIsIgnored() async throws {
        let (device, root) = try device()
        let name = "mem-../../escape"
        await device.coordinator.apply(modifications: [record(name, body: body)], deletions: [])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "escape.md").path) && !FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appending(path: "escape.md").path))
        #expect(MemoryFiles.slot(of: name) == nil && MemoryFiles.slot(of: "mem-.hidden") == nil)
    }

    @Test func aRemoteTombstoneKeepsTheFileAndHidesTheFact() async throws {
        let root = TestScratch.url("memory-root-\(UUID().uuidString)")
        let store = MemoryStore(directory: root.appending(path: "memory"), embedder: nil)
        let device = try Device(extra: { _ in [MemoryItemCodec(root: root, memory: store)] })
        await device.coordinator.apply(modifications: [record("mem-tea", body: body)], deletions: [])
        #expect(await store.fact(id: "tea") != nil)
        let tombstone = "---\nforgotten: 2026-11-28T10:00:00Z\nforgotten_by: \"iPhone\"\nforgotten_reason: \"\"\n---\n"
        await device.coordinator.apply(modifications: [record("mem-tea", body: tombstone, body: 200)], deletions: [])
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "memory/tea.md").path), "the tombstone stays, so the forget reaches every device")
        let left = await store.list()
        #expect(await store.fact(id: "tea") == nil && left.isEmpty)
    }

    @Test func aMissingFileIsNeverSentAsADelete() async throws {
        let (device, root) = try device()
        let codec = MemoryItemCodec(root: root, memory: MemoryStore(directory: root.appending(path: "memory"), embedder: nil))
        let key = SyncKey(.memoryItem, "mem-gone")
        let outcome = try await device.database.reader.read { db in try codec.encode(key, into: CKRecord(recordType: SyncType.memoryItem.rawValue, recordID: key.recordID), in: db) }
        #expect({ if case .wait = outcome { true } else { false } }())
    }

    @Test func aBodyOverSixteenKilobytesIsNeitherSentNorApplied() async throws {
        let (device, root) = try device()
        let huge = String(repeating: "a", count: MemoryFiles.maxBytes + 1)
        await device.coordinator.apply(modifications: [record("mem-huge", body: huge)], deletions: [])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "memory/huge.md").path))
    }
}
