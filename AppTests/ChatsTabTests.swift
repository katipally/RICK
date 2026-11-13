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
        XCTAssertEqual(vm.chatsMode, .list, "leaving Chats leaves the list for the way back")
        vm.select(.chats, landing: .list)
        XCTAssertEqual(vm.chatsMode, .list)
        vm.select(.chats)
        XCTAssertEqual(vm.chatsMode, .live)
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
        XCTAssertLessThanOrEqual(list.height, vm.homeMaxHeight)
        XCTAssertLessThanOrEqual(list.height, vm.openContentSize(for: .chats, chats: .live).height)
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
}
