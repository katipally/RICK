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

    func testADayChatIsTitledTodayYesterdayThenItsWeekday() {
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(DayTitle.text(for: "2026-11-17", today: "2026-11-17", locale: en), "Today, Nov 17")
        XCTAssertEqual(DayTitle.text(for: "2026-11-16", today: "2026-11-17", locale: en), "Yesterday, Nov 16")
        XCTAssertEqual(DayTitle.text(for: "2026-11-15", today: "2026-11-17", locale: en), "Sun, Nov 15")
        XCTAssertNotEqual(DayTitle.text(for: "2026-11-15", today: "2026-11-17", locale: Locale(identifier: "de_DE")), "Sun, Nov 15", "the weekday follows the locale")
    }

    private func dayBrowser(_ chat: ChatStore, daysAgo: [Int]) async throws -> HistoryBrowser {
        await chat.sessions.setIdleGap(0)
        let now = Date()
        for ago in daysAgo.sorted(by: >) {
            let at = now - Double(ago) * 86_400
            _ = try await chat.sessions.beginUserTurn(now: at)
            try await chat.sessions.append(role: .user, content: [.text("Day \(ago)")], status: .complete, now: at)
            try await chat.sessions.closeCurrentSegment(now: at + 5)
        }
        let browser = HistoryBrowser(sessions: chat.sessions)
        await browser.show(query: "")
        return browser
    }

    func testDaysGroupByDayAsRecentRowsThenLastWeekThenMonths() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = try await dayBrowser(chat, daysAgo: [0, 2, 9, 40, 41])
        XCTAssertEqual(browser.days.count, 5)
        let sections = DaySection.build(browser.days, today: browser.today)
        XCTAssertEqual(sections.map(\.id).prefix(2), ["recent", "week"])
        XCTAssertEqual(sections[0].days.count, 2)
        XCTAssertNil(sections[0].title, "the last seven days are plain rows")
        XCTAssertNotNil(sections[1].title)
        XCTAssertTrue(sections.dropFirst(2).allSatisfy { $0.id.hasPrefix("month:") && $0.title != nil })
        XCTAssertEqual(sections.flatMap(\.days).count, 5)
        XCTAssertTrue(DaySection.build([], today: nil).isEmpty, "zero chats make no groups")
    }

    func testASideChatCarriesTheDayItBranchedFromForItsFromLabel() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = try await dayBrowser(chat, daysAgo: [3])
        let parent = try XCTUnwrap(browser.days.first)
        _ = try await chat.sessions.createSideChat(title: "Tax docs", parent: parent.chat.id)
        await browser.show(query: "")
        let side = try XCTUnwrap(browser.sideEntries.first?.summary)
        XCTAssertEqual(side.parentID, parent.chat.id)
        let label = try XCTUnwrap(side.parentDay.flatMap(SessionManager.dayLabel))
        XCTAssertEqual(label, try XCTUnwrap(DayTitle.date(parent.day)).formatted(.dateTime.month(.abbreviated).day()))
        XCTAssertFalse(browser.isEmpty)
    }

    func testAPersonWithOnlySideChatsIsNotShownAsEmpty() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await chat.sessions.createSideChat(title: "Lisbon trip")
        let browser = HistoryBrowser(sessions: chat.sessions)
        await browser.show(query: "")
        XCTAssertTrue(browser.days.isEmpty)
        XCTAssertFalse(browser.isEmpty)
    }

    func testASectionShowsOnlyItsOwnRows() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = try await dayBrowser(chat, daysAgo: [2])
        let side = try await chat.sessions.createSideChat(title: "Lisbon trip")
        try await chat.sessions.resumeSegment(side)
        try await chat.sessions.append(role: .user, content: [.text("Day trip ideas")], status: .complete)
        await browser.show(query: "")
        XCTAssertEqual(browser.sideEntries.count, 1)
        XCTAssertEqual(browser.days.count, 1)
        XCTAssertTrue(browser.sideEntries.allSatisfy { $0.summary.side })
        XCTAssertTrue(browser.days.allSatisfy { !$0.chat.side })
        await browser.show(query: "Day")
        XCTAssertFalse(browser.results(side: false).isEmpty)
        XCTAssertFalse(browser.results(side: true).isEmpty)
        XCTAssertTrue(browser.results(side: false).allSatisfy { !$0.summary.side })
        XCTAssertTrue(browser.results(side: true).allSatisfy { $0.summary.side })
    }

    func testOnlyTasksCarriesTheNeedsYouCount() {
        XCTAssertEqual(ChatsSection.items(needsYou: 0).map(\.title), ["Main", "Side", "Tasks"])
        XCTAssertEqual(ChatsSection.items(needsYou: 2).last?.title, "Tasks (2)")
        XCTAssertEqual(HistoryUIState().section, .main)
    }
}
