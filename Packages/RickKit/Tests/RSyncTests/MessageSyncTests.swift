import CloudKit
import CryptoKit
import Foundation
import GRDB
import os
import RChat
import RStore
import Testing
@testable import RSync

struct MessageSyncTests {
    private func tricky() throws -> (blocks: [ContentBlock], replay: Replay) {
        let replay = try #require(Replay(entries: [.reasoning("caf\u{65}\u{301} \u{1F9D1}\u{200D}\u{1F4BB} \u{202E}rtl\r\nline two\r\n", signature: "SIG==", producer: "Anthropic"), .response("Done.\n\n")]))
        var reply = Reply(text: "Done.\n\n")
        reply.attach(replay)
        return (reply.blocks, replay)
    }

    /// A conversation with one finished reply on `source`, and both records as that device would send them.
    private func sentConversation(on source: Device) async throws -> (segment: String, message: String, records: [CKRecord]) {
        let segment = try await source.sessions.beginUserTurn().segmentID
        _ = try await source.sessions.append(role: .user, content: [.text("hi")], status: .complete, to: segment)
        let blocks = try tricky().blocks
        let message = try await source.sessions.append(role: .assistant, content: blocks, status: .complete, to: segment)
        let segmentKey = SyncKey(.segment, SyncName.segment(segment))
        try await source.markSent(segmentKey)
        let records = [try await source.encode(segmentKey, with: SegmentCodec()), try await source.encode(SyncKey(.message, SyncName.message(message)), with: MessageCodec())]
        return (segment, message, records)
    }

    private func storedContent(_ message: String, on device: Device) async throws -> String? {
        try await device.database.reader.read { try String.fetchOne($0, sql: "SELECT content_json FROM message WHERE id = ?", arguments: [message]) }
    }

    @Test func aReplayBlockReachesAnotherDeviceByteForByte() async throws {
        let mac = try Device(), phone = try Device()
        let sent = try await sentConversation(on: mac)
        await phone.coordinator.apply(modifications: sent.records, deletions: [])
        let before = try #require(try await storedContent(sent.message, on: mac)), after = try #require(try await storedContent(sent.message, on: phone))
        #expect(Data(before.utf8) == Data(after.utf8))
        #expect(SHA256.hash(data: Data(before.utf8)) == SHA256.hash(data: Data(after.utf8)))
        let arrived = await phone.sessions.messages(inSegment: sent.segment)
        #expect(arrived.last?.content.contains(.replay(try tricky().replay)) == true)
    }

    private final class Heard: SyncChangeSink, @unchecked Sendable {
        private let lock = NSLock()
        private var keys = Set<SyncKey>()
        var all: Set<SyncKey> { lock.withLock { keys } }
        func synced(_ keys: Set<SyncKey>) async { lock.withLock { self.keys.formUnion(keys) } }
    }

    @Test func aMessageDeletedElsewhereStillTellsTheSinksWhichConversationChanged() async throws {
        let source = try Device(), target = try Device()
        let (segment, message, records) = try await sentConversation(on: source)
        await target.coordinator.apply(modifications: records, deletions: [])
        let heard = Heard()
        await target.coordinator.addSink(heard)
        await target.coordinator.apply(modifications: [], deletions: [SyncKey(.message, SyncName.message(message)).recordID])
        #expect(heard.all.contains(SyncKey(.segment, SyncName.segment(segment))))
        #expect(try await storedContent(message, on: target) == nil)
    }

    @Test func aMessageWhoseChecksumDoesNotMatchIsLeftOut() async throws {
        let mac = try Device(), phone = try Device()
        let sent = try await sentConversation(on: mac)
        let message = try #require(sent.records.last)
        message["content"] = Data("{\"tampered\":true}".utf8)
        await phone.coordinator.apply(modifications: sent.records, deletions: [])
        #expect(try await storedContent(sent.message, on: phone) == nil)
    }

    @Test func aMessageWaitsUntilItsConversationHasBeenSent() async throws {
        let device = try Device()
        let segment = try await device.sessions.beginUserTurn().segmentID
        let message = try await device.sessions.append(role: .user, content: [.text("hi")], status: .complete, to: segment)
        let key = SyncKey(.message, SyncName.message(message))
        let record = CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
        let outcome = try await device.database.writer.write { try MessageCodec().encode(key, into: record, in: $0) }
        guard case .wait = outcome else { Issue.record("expected wait, got \(outcome)"); return }
        try await device.markSent(SyncKey(.segment, SyncName.segment(segment)))
        let sent = try await device.database.writer.write { try MessageCodec().encode(key, into: record, in: $0) }
        guard case .send = sent else { Issue.record("expected send, got \(sent)"); return }
    }

    @Test func aStreamingReplyIsQueuedOnlyWhenItSettles() async throws {
        let device = try Device()
        let segment = try await device.sessions.beginUserTurn().segmentID
        let reply = try await device.sessions.append(role: .assistant, content: [], status: .streaming, to: segment)
        let name = SyncName.message(reply)
        #expect(!(try await device.queued(.message)).contains(name))
        try await device.sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("partial")])
        #expect(!(try await device.queued(.message)).contains(name), "a checkpoint is not a settled message")
        try await device.sessions.updateStatus(messageID: reply, status: .complete, content: [.text("whole")])
        #expect((try await device.queued(.message)).contains(name))
    }

    @Test func applyingARemoteChangeQueuesNothingAndLeavesTheFlagDown() async throws {
        let mac = try Device(), phone = try Device()
        let sent = try await sentConversation(on: mac)
        await phone.coordinator.apply(modifications: sent.records, deletions: [])
        #expect(try await phone.queued().isEmpty)
        #expect(try await phone.database.reader.read { try Int.fetchOne($0, sql: "SELECT applying FROM sync_flag") } == 0)
        _ = try await phone.sessions.append(role: .user, content: [.text("local")], status: .complete, to: sent.segment)
        #expect(try await phone.queued(.message).count == 1, "a local edit after the apply is queued again")
    }

    @Test func repeatedEditsOfOneMessageKeepOneRowWithTheNewestSeq() async throws {
        let device = try Device()
        let segment = try await device.sessions.beginUserTurn().segmentID
        let message = try await device.sessions.append(role: .assistant, content: [.text("a")], status: .complete, to: segment)
        let name = SyncName.message(message)
        let first = try await device.database.reader.read { try Int64.fetchOne($0, sql: "SELECT seq FROM sync_outbox WHERE record_name = ?", arguments: [name]) }
        for round in 0..<100 { try await device.database.writer.write { try $0.execute(sql: "UPDATE message SET model = ? WHERE id = ?", arguments: ["m\(round)", message]) } }
        let rows = try await device.database.reader.read { try Int64.fetchAll($0, sql: "SELECT seq FROM sync_outbox WHERE record_name = ?", arguments: [name]) }
        #expect(rows.count == 1)
        #expect((rows.first ?? 0) > (first ?? 0), "a new edit moves the row to the back so a send in flight does not remove it")
    }

    @Test func tenThousandEditsOfAHundredMessagesLeaveAHundredRows() async throws {
        let device = try Device()
        let segment = try await device.sessions.beginUserTurn().segmentID
        var made: [String] = []
        for _ in 0..<100 { made.append(try await device.sessions.append(role: .assistant, content: [.text("a")], status: .complete, to: segment)) }
        let ids = made
        try await device.database.writer.write { db in
            for edit in 0..<10_000 { try db.execute(sql: "UPDATE message SET model = ? WHERE id = ?", arguments: ["m\(edit)", ids[edit % ids.count]]) }
        }
        #expect(try await device.queued(.message).count == 100)
    }

    @Test func oneInsertProducesOneSignal() async throws {
        let device = try Device()
        let segment = try await device.sessions.beginUserTurn().segmentID
        let signals = OSAllocatedUnfairLock(initialState: 0)
        let stream = SyncOutbox.changes(in: device.database)
        let watcher = Task { for await _ in stream { signals.withLock { $0 += 1 } } }
        defer { watcher.cancel() }
        try await device.database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at, active, kind) VALUES ('one', ?, 50, 'user', 'complete', '[]', CURRENT_TIMESTAMP, 1, 'chat')
                """, arguments: [segment])
        }
        #expect(await settles { signals.withLock { $0 } >= 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(signals.withLock { $0 } == 1)
    }

    @Test func aMessageThatTakesAnOccupiedSlotMovesToTheEndOnBothDevices() async throws {
        let mac = try Device(), phone = try Device()
        let sent = try await sentConversation(on: mac)
        await phone.coordinator.apply(modifications: sent.records, deletions: [])
        let key = SyncKey(.message, SyncName.message("later"))
        let record = CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
        let json = Data("[]".utf8)
        record["segment"] = CKRecord.Reference(recordID: SyncKey(.segment, SyncName.segment(sent.segment)).recordID, action: .deleteSelf)
        record["seq"] = 1; record["role"] = "user"; record["status"] = "complete"; record["content"] = json; record["contentSha"] = Data(SHA256.hash(data: json)); record["createdAt"] = Date.now.addingTimeInterval(60)
        await phone.coordinator.apply(modifications: [record], deletions: [])
        let seqs = try await phone.database.reader.read { try Int.fetchAll($0, sql: "SELECT seq FROM message WHERE segment_id = ? ORDER BY seq", arguments: [sent.segment]) }
        #expect(seqs == [1, 2], "the reply holds slot 1 and the later message moved past it")
        #expect(try await phone.database.reader.read { try String.fetchOne($0, sql: "SELECT id FROM message WHERE segment_id = ? AND seq = 2", arguments: [sent.segment]) } == "later")
    }

    @Test func aFirstSyncOfTenThousandMessagesAppliesAllOfThemAndRecomputesTheCountersOnce() async throws {
        let mac = try Device(), phone = try Device()
        let sent = try await sentConversation(on: mac)
        let segmentKey = SyncKey(.segment, SyncName.segment(sent.segment))
        let json = Data("[]".utf8), sha = Data(SHA256.hash(data: json)), parent = CKRecord.Reference(recordID: segmentKey.recordID, action: .deleteSelf)
        var batch = [sent.records[0]]
        for n in 0..<10_000 {
            let key = SyncKey(.message, SyncName.message("bulk-\(n)"))
            let record = CKRecord(recordType: key.type.rawValue, recordID: key.recordID)
            record["segment"] = parent; record["seq"] = n + 10; record["role"] = "user"; record["status"] = "complete"; record["content"] = json; record["contentSha"] = sha; record["createdAt"] = Date(timeIntervalSince1970: 1_800_000_000 + Double(n))
            batch.append(record)
        }
        await phone.coordinator.apply(modifications: batch, deletions: [])
        #expect(try await phone.database.reader.read { try Int.fetchOne($0, sql: "SELECT message_count FROM segment WHERE id = ?", arguments: [sent.segment]) } == 10_000)
        #expect(try await phone.queued().isEmpty)
    }
}
