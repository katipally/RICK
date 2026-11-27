@testable import Rick
import Foundation
import RChat
import RHome
import RStore
import XCTest

@MainActor
final class TranscriptPagingTests: XCTestCase {
    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-paging-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    private func fill(_ chat: ChatStore, count: Int, to segment: String) async throws {
        for index in 0..<count {
            try await chat.sessions.append(role: index.isMultiple(of: 2) ? .user : .assistant, content: [.text("m\(index)")], status: .complete, to: segment)
        }
    }

    func testEarlierMessagesPageInAboveTheShownOnesUntilTheStart() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let page = ChatStore.shownMessages
        let total = 2 * page + page / 2
        let segment = try await chat.sessions.beginUserTurn().segmentID
        try await fill(chat, count: total, to: segment)

        chat.continueConversation(segmentID: segment)
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.messages.count, page)
        XCTAssertEqual(chat.messages.first?.text, "m\(total - page)")
        XCTAssertTrue(chat.hasEarlier)

        await chat.showEarlier()
        XCTAssertEqual(chat.messages.count, 2 * page)
        XCTAssertEqual(chat.messages.first?.text, "m\(total - 2 * page)")
        XCTAssertEqual(chat.messages.map(\.text), (total - 2 * page..<total).map { "m\($0)" }, "oldest first, nothing twice")
        XCTAssertTrue(chat.hasEarlier)

        await chat.showEarlier()
        XCTAssertEqual(chat.messages.count, total)
        XCTAssertEqual(chat.messages.first?.text, "m0")
        XCTAssertFalse(chat.hasEarlier, "a short page reached the start")
        await chat.showEarlier()
        XCTAssertEqual(chat.messages.count, total)
    }

    func testAShortOrEmptyConversationHasNothingEarlierAndASwitchForgetsThePage() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let long = try await chat.sessions.beginUserTurn().segmentID
        try await fill(chat, count: ChatStore.shownMessages + 1, to: long)
        let short = try await chat.sessions.createSideChat(title: "")
        try await fill(chat, count: 3, to: short)

        chat.continueConversation(segmentID: long)
        await chat.finishPendingResponse()
        XCTAssertTrue(chat.hasEarlier)
        chat.continueConversation(segmentID: short)
        await chat.finishPendingResponse()
        XCTAssertFalse(chat.hasEarlier)
        await chat.showEarlier()
        XCTAssertEqual(chat.messages.map(\.text), ["m0", "m1", "m2"])
    }
}
