@testable import Rick
import AppKit
import XCTest

@MainActor
final class ChatsTabTests: XCTestCase {
    private func makeVM() throws -> NotchViewModel { NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first)) }

    func testTabsRunChatsRoutinesConnectionsSettings() {
        XCTAssertEqual(NotchViewModel.Tab.allCases, [.chats, .routines, .connections, .settings])
    }

    func testComingBackToChatsLandsOnTheListButAnAskLandsOnTheConversation() throws {
        let vm = try makeVM()
        vm.open(on: .chats)
        XCTAssertEqual(vm.chatsMode, .live)
        vm.select(.settings)
        XCTAssertEqual(vm.chatsMode, .live, "leaving Chats changes nothing in it, so the outgoing tab does no work while it swaps out")
        vm.select(.chats, landing: .list)
        XCTAssertEqual(vm.chatsMode, .list)
        vm.select(.chats)
        XCTAssertEqual(vm.chatsMode, .live)
    }

    func testLeavingChatsNeverFlipsItToTheListBeforeTheSwap() throws {
        let vm = try makeVM()
        vm.open(on: .chats)
        for tab in [NotchViewModel.Tab.routines, .connections, .settings] {
            vm.select(tab)
            XCTAssertEqual(vm.chatsMode, .live, "the list is built when someone arrives asking for it, not as Chats leaves")
        }
        vm.select(.chats, landing: .list)
        XCTAssertEqual(vm.chatsMode, .list)
    }

    func testOpeningTheClosedNotchLandsOnTheConversation() throws {
        let vm = try makeVM()
        vm.open(on: .chats, landing: .list)
        XCTAssertEqual(vm.chatsMode, .list)
        vm.close()
        vm.open()
        XCTAssertEqual(vm.chatsMode, .live)
        XCTAssertEqual(vm.selectedTab, .chats)
    }

    func testARequestForATabWhileSettingUpJustOpensSetup() throws {
        let vm = try makeVM()
        vm.beginOnboarding()
        vm.open(on: .settings)
        XCTAssertTrue(vm.isOnboarding)
        XCTAssertEqual(vm.selectedTab, .chats)
        vm.close()
        vm.open(on: .routines)
        XCTAssertEqual(vm.selectedTab, .chats)
        XCTAssertEqual(vm.state, .open)
    }

    func testTheListSizeIgnoresTheTranscriptAndStaysOnTheDisplay() throws {
        let vm = try makeVM()
        vm.homeBodyHeight = 100_000
        let list = vm.openContentSize(for: .chats, chats: .list)
        XCTAssertLessThanOrEqual(list.height, vm.panelMaxHeight)
        XCTAssertLessThanOrEqual(list.height, vm.openContentSize(for: .chats, chats: .live).height)
    }

    func testTheListsBottomInsetFollowsTheComposerHeightPlusTheFade() throws {
        let vm = try makeVM()
        XCTAssertEqual(vm.listBottomInset, RickSize.fadeEdge, "no composer, only the fade's own inset")
        vm.noteComposerHeight(NotchMetrics.composerButton)
        XCTAssertEqual(vm.listBottomInset, NotchMetrics.composerButton + RickSize.fadeEdge)
        vm.noteComposerHeight(212)
        XCTAssertEqual(vm.listBottomInset, 212 + RickSize.fadeEdge, "a multi-line draft pushes the inset up")
        vm.noteComposerHeight(NotchMetrics.composerButton)
        XCTAssertEqual(vm.listBottomInset, NotchMetrics.composerButton + RickSize.fadeEdge, "and sending it brings the inset back down")
        vm.noteComposerHeight(0)
        XCTAssertEqual(vm.listBottomInset, RickSize.fadeEdge)
    }

    func testSwitchingTabsRemembersWhichWayItMoved() throws {
        let vm = try makeVM()
        vm.open(on: .chats)
        vm.select(.connections)
        XCTAssertTrue(vm.tabForward)
        vm.select(.routines)
        XCTAssertFalse(vm.tabForward)
    }

    func testDayBucketsSplitTodayYesterdayAndEarlier() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 8, hour: 0, minute: 30)))
        XCTAssertEqual(DayBucket.of(now, now: now, calendar: calendar), .today)
        XCTAssertEqual(DayBucket.of(now.addingTimeInterval(-3600), now: now, calendar: calendar), .yesterday, "an hour ago is before midnight")
        XCTAssertEqual(DayBucket.of(now.addingTimeInterval(-86_400), now: now, calendar: calendar), .yesterday)
        XCTAssertEqual(DayBucket.of(now.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar), .earlier)
    }

    func testAnEditorInsideARowScrollsThatRowIntoViewAndTheNewSideChatEditorNeedsNoScroll() {
        XCTAssertEqual(HistoryView.Inline.delete("a").revealID, "a")
        XCTAssertEqual(HistoryView.Inline.rename("b").revealID, "b")
        XCTAssertNil(HistoryView.Inline.newSideChat.revealID, "it sits above the list")
    }
}
