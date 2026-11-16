import Foundation
import Testing
import RChat
@testable import RStore

@Suite struct RecentAttachmentsTests {
    private static let origin = Date(timeIntervalSince1970: 1_700_000_000)

    private func make() throws -> (RickDatabase, AttachmentStore, SessionManager, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "recent-attachments-\(UUID().uuidString)")
        let store = AttachmentStore(directory: directory)
        let database = try RickDatabase.inMemory()
        return (database, store, SessionManager(database: database, attachments: store), directory)
    }

    @Test func imagesAndTextFilesComeBackNewestFirstWithTheirNames() async throws {
        let (database, store, sessions, directory) = try make()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await sessions.beginUserTurn(now: Self.origin)
        try await sessions.append(role: .user, content: [.text("hello")], status: .complete, now: Self.origin)
        try await sessions.append(role: .user, content: [.text("Look"), .text("Attached file: notes.md\nline one\nline two")], status: .complete, now: Self.origin.addingTimeInterval(10))
        try await sessions.append(role: .assistant, content: [.text("Attached file: not-the-users.txt\nx")], status: .complete, now: Self.origin.addingTimeInterval(15))
        try await sessions.append(role: .user, content: [.image(ImageSource(mediaType: "image/jpeg", base64Data: Data("pixels".utf8).base64EncodedString()))], status: .complete, now: Self.origin.addingTimeInterval(20))
        let found = await RecentAttachments.list(in: database)
        #expect(found.map(\.name) == [nil, "notes.md"])
        #expect(found.first?.isImage == true && found.last?.date == Self.origin.addingTimeInterval(10))
        guard case .text(let name, let text)? = await RecentAttachments.content(of: found[1].id, in: database, store: store) else { Issue.record(Comment(rawValue: "text content missing")); return }
        #expect(name == "notes.md" && text == "line one\nline two")
        guard case .image(let image)? = await RecentAttachments.content(of: found[0].id, in: database, store: store) else { Issue.record(Comment(rawValue: "image content missing")); return }
        #expect(Data(base64Encoded: image.base64Data) == Data("pixels".utf8) && image.mediaType == "image/jpeg")
    }

    @Test func noMessagesOrAMissingFileGiveNothingNotAnError() async throws {
        let (database, store, sessions, directory) = try make()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await RecentAttachments.list(in: database).isEmpty)
        #expect(await RecentAttachments.content(of: "nope#0", in: database, store: store) == nil)
        #expect(await RecentAttachments.content(of: "garbage", in: database, store: store) == nil)
        _ = try await sessions.beginUserTurn(now: Self.origin)
        try await sessions.append(role: .user, content: [.image(ImageSource(mediaType: "image/png", base64Data: "aGk="))], status: .complete, now: Self.origin)
        let found = await RecentAttachments.list(in: database)
        try FileManager.default.removeItem(at: directory)
        #expect(await RecentAttachments.content(of: found[0].id, in: database, store: store) == nil, "the stored file is gone")
        #expect(await RecentAttachments.content(of: found[0].id + "9", in: database, store: store) == nil)
    }

    @Test func aLongHistoryIsScannedToTheCapAndTheListToTheLimit() async throws {
        let (database, _, sessions, directory) = try make()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await sessions.beginUserTurn(now: Self.origin)
        for index in 0..<(RecentAttachments.scanCap + 20) {
            try await sessions.append(role: .user, content: [.text("Attached file: f\(index).txt\nx")], status: .complete, now: Self.origin.addingTimeInterval(Double(index)))
        }
        #expect(await RecentAttachments.list(in: database, limit: 500).count == RecentAttachments.scanCap)
        #expect(await RecentAttachments.list(in: database, limit: 5).map(\.name) == (0..<5).map { "f\(RecentAttachments.scanCap + 19 - $0).txt" })
    }

    @Test func aTextBlockWithoutABodyHasAnEmptyOne() {
        #expect(SavedAttachment.split("Attached file: empty.txt")?.text == "")
        #expect(SavedAttachment.split("Attached file: a b.txt\n\nx")?.text == "\nx")
        #expect(SavedAttachment.split("plain words") == nil)
    }

    @Test func aMessageWithAnUnreadableDateIsSkippedNotFatal() async throws {
        let (database, _, sessions, directory) = try make()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await sessions.beginUserTurn(now: Self.origin)
        try await sessions.append(role: .user, content: [.text("Attached file: kept.md\nx")], status: .complete, now: Self.origin)
        try await sessions.append(role: .user, content: [.text("Attached file: broken.md\nx")], status: .complete, now: Self.origin.addingTimeInterval(10))
        try await database.writer.write { db in try db.execute(sql: "UPDATE message SET created_at = 'garbage' WHERE content_json LIKE '%broken.md%'") }
        #expect(await RecentAttachments.list(in: database).map(\.name) == ["kept.md"])
    }
}
