@testable import Rick
import AppKit
import Foundation
import RChat
import RHome
import RStore
import XCTest

@MainActor
final class HistoryAttachTests: XCTestCase {
    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-attach-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    private func liveChat() async throws -> (ChatStore, URL, String) {
        let (chat, root) = try makeChat()
        let id = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("First")], status: .complete)
        chat.continueConversation(segmentID: id)
        await chat.finishPendingResponse()
        return (chat, root, id)
    }

    private func file(in root: URL) throws -> URL {
        let url = root.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: url)
        return url
    }

    func testADropThatLoadsAfterTheDraftChangedDoesNotLandInTheNextDraft() async throws {
        let (chat, root, id) = try await liveChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.attach(items: [.file(try file(in: root))])
        chat.conversationDeleted(id)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(chat.attachments.isEmpty, "the file was dropped on a draft that no longer exists")
        XCTAssertNil(chat.errorText)
    }

    func testDeletingTheCurrentChatLeavesAFreshConsistentChat() async throws {
        let (chat, root, id) = try await liveChat()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(chat.activeSegmentID, id)
        XCTAssertFalse(chat.messages.isEmpty)
        try await chat.sessions.deleteSegment(id)
        chat.conversationDeleted(id)
        XCTAssertNil(chat.activeSegmentID, "no id of a chat that is gone")
        XCTAssertTrue(chat.messages.isEmpty, "the live transcript is cleared")
        XCTAssertEqual(chat.phase, .idle)
        let fresh = try await chat.sessions.beginUserTurn().segmentID
        XCTAssertNotEqual(fresh, id, "the next message starts a new conversation")
        let gone = await chat.sessions.segment(id)
        XCTAssertNil(gone)
    }

    func testADropOnTheSameDraftStillLands() async throws {
        let (chat, root, _) = try await liveChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.attach(items: [.file(try file(in: root))])
        let deadline = ContinuousClock.now + .seconds(3)
        while chat.attachments.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(chat.attachments.map(\.filename), ["note.txt"])
    }

    func testTheDayGroupingIsBuiltOnceUntilTheEntriesChange() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await chat.sessions.beginUserTurn()
        try await chat.sessions.append(role: .user, content: [.text("One")], status: .complete)
        try await chat.sessions.closeCurrentSegment()
        _ = try await chat.sessions.beginUserTurn()
        try await chat.sessions.append(role: .user, content: [.text("Two")], status: .complete)
        let browser = HistoryBrowser(sessions: chat.sessions)
        await browser.show(query: "")
        let first = browser.grouped(excluding: nil)
        XCTAssertFalse(first.isEmpty)
        for _ in 0..<20 { _ = browser.grouped(excluding: nil) }
        XCTAssertEqual(browser.groupBuilds, 1, "a streaming redraw reads the groups again and again")
        _ = browser.grouped(excluding: browser.entries[0].id)
        XCTAssertEqual(browser.groupBuilds, 2, "a different exclusion is a different answer")
        browser.rename(browser.entries[0].id, to: "Renamed")
        _ = browser.grouped(excluding: nil)
        XCTAssertEqual(browser.groupBuilds, 3, "a change to the entries invalidates it")
        XCTAssertEqual(browser.grouped(excluding: nil).flatMap(\.entries).count, browser.entries.count)
    }
}
