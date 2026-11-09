import Foundation
import Testing
import RChat
@testable import RStore

@Suite struct AttachmentOrphanTests {
    private static let origin = Date(timeIntervalSince1970: 1_700_000_000)
    private static let week: TimeInterval = 7 * 24 * 3600

    private func name(_ letter: Character) -> String { String(repeating: letter, count: 64) + ".png" }

    private func plant(_ file: String, in directory: URL, daysOld: Double) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(file)
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-daysOld * 86_400)], ofItemAtPath: url.path)
    }

    private func exists(_ file: String, in directory: URL) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path) }

    @Test func storingAPictureKeepsItsTimelineFrame() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tagged-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let stored = try AttachmentStore(directory: directory).store(ImageSource(mediaType: "image/jpeg", base64Data: Data("pixels".utf8).base64EncodedString(), name: "Safari", timelineFrame: 7))
        #expect(stored.file != nil && stored.timelineFrame == 7 && stored.name == "Safari")
    }

    @Test func onlyOldFilesNothingNamesAreRemoved() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "orphans-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AttachmentStore(directory: directory)
        let database = try RickDatabase.inMemory()
        let sessions = SessionManager(database: database, attachments: store)
        _ = try await sessions.beginUserTurn(now: Self.origin)
        try await sessions.append(role: .user, content: [.image(ImageSource(mediaType: "image/png", base64Data: Data("pixels".utf8).base64EncodedString()))], status: .complete, now: Self.origin)
        let referenced = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)], ofItemAtPath: directory.appendingPathComponent(referenced).path)
        try await sessions.append(role: .assistant, content: [.text("Here: attachment:\(name("c"))")], status: .complete, now: Self.origin.addingTimeInterval(1))
        try plant(name("a"), in: directory, daysOld: 30)
        try plant(name("b"), in: directory, daysOld: 1)
        try plant(name("c"), in: directory, daysOld: 30)
        try plant("notes.txt", in: directory, daysOld: 30)

        #expect(try await store.removeOrphans(from: database) == 1)
        #expect(!exists(name("a"), in: directory))
        #expect(exists(name("b"), in: directory), "inside the grace period")
        #expect(exists(name("c"), in: directory), "named in a saved message")
        #expect(exists(referenced, in: directory), "has a reference row")
        #expect(exists("notes.txt", in: directory), "not a file the store wrote")
    }

    @Test func attachingAStoredImageAgainRestartsItsGracePeriod() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "orphans-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AttachmentStore(directory: directory)
        let source = ImageSource(mediaType: "image/png", base64Data: Data("pixels".utf8).base64EncodedString())
        let file = try #require(try store.store(source).file)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)], ofItemAtPath: directory.appendingPathComponent(file).path)
        _ = try store.store(source)
        #expect(try await store.removeOrphans(from: try RickDatabase.inMemory()) == 0)
        #expect(exists(file, in: directory))
    }

    @Test func aMissingFolderAndTheSearchLimitAreHandled() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "orphans-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AttachmentStore(directory: directory)
        let database = try RickDatabase.inMemory()
        #expect(try await store.removeOrphans(from: database) == 0)
        for letter in "abcd" { try plant(name(letter), in: directory, daysOld: 30) }
        #expect(try await store.removeOrphans(from: database, limit: 3) == 3)
        #expect(try await store.removeOrphans(from: database, limit: 3) == 1)
    }
}
