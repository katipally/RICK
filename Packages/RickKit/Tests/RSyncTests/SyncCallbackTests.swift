import CloudKit
import Foundation
import RHome
import RStore
import RTestSupport
import Testing
@testable import RSync

private enum Lineage { @TaskLocal static var insideDelegate = false }

@Suite struct SyncCallbackTests {
    private func coordinator() throws -> SyncCoordinator {
        SyncCoordinator(database: try RickDatabase.inMemory(), home: RickHome(root: TestScratch.url("device-\(UUID().uuidString)")), codecs: [])
    }

    private func partial(_ codes: [CKError.Code]) -> CKError {
        var items: [AnyHashable: Error] = [:]
        for (index, code) in codes.enumerated() { items[CKRecord.ID(recordName: "r\(index)")] = CKError(code) }
        return CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: items])
    }

    @Test func offDelegateDropsTheCallersTaskLocalsAndKeepsTheResult() async throws {
        let inherited = Lineage.$insideDelegate.withValue(true) { Lineage.insideDelegate }
        #expect(inherited)
        let seen = try await Lineage.$insideDelegate.withValue(true) {
            try await SyncCoordinator.offDelegate { Lineage.insideDelegate }
        }
        #expect(!seen)
    }

    @Test func offDelegateRethrowsTheCallsError() async {
        await #expect(throws: CKError.self) { try await SyncCoordinator.offDelegate { throw CKError(.networkFailure) } }
    }

    @Test func aPartialFailureOfOnlyConflictsIsNotAProblem() {
        #expect(SyncCoordinator.isConflictOnly(partial([.serverRecordChanged])))
        #expect(SyncCoordinator.isConflictOnly(partial([.serverRecordChanged, .serverRecordChanged])))
        #expect(SyncCoordinator.isConflictOnly(CKError(.serverRecordChanged)))
    }

    @Test func aPartialFailureWithAnyOtherErrorStillIs() {
        #expect(!SyncCoordinator.isConflictOnly(partial([.serverRecordChanged, .quotaExceeded])))
        #expect(!SyncCoordinator.isConflictOnly(partial([])))
        #expect(!SyncCoordinator.isConflictOnly(CKError(.networkFailure)))
        #expect(!SyncCoordinator.isConflictOnly(CocoaError(.fileNoSuchFile)))
    }

    @Test func aConflictPublishesNoFailureAndARealErrorDoes() async {
        let coordinator = try! coordinator()
        await coordinator.note(partial([.serverRecordChanged]))
        #expect(await coordinator.current == .unavailable(.disabled))
        await coordinator.note(CKError(.networkFailure))
        #expect(await coordinator.current != .unavailable(.disabled))
    }

    @Test func theChatQueueSkipsOtherTypesAndRowsAlreadyHanded() async throws {
        let database = try RickDatabase.inMemory()
        try await database.writer.write { try SyncOutbox.enqueue([SyncKey(.bookmark, "bm-1"), SyncKey(.message, "msg-1"), SyncKey(.memoryItem, "mem-a"), SyncKey(.segment, "seg-1")], in: $0) }
        let all = try await database.reader.read { try SyncOutbox.chat(after: 0, limit: 10, in: $0) }
        #expect(all.map(\.key.name) == ["msg-1", "seg-1"])
        let later = try await database.reader.read { try SyncOutbox.chat(after: all[0].seq, limit: 10, in: $0) }
        #expect(later.map(\.key.name) == ["seg-1"])
    }
}
