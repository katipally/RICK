@testable import Rick
import Foundation
import RHome
import RStore
import XCTest

final class BriefLiveTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int) -> Date { calendar.date(from: DateComponents(year: 2027, month: 3, day: day, hour: hour))! }

    func testRemindMeTomorrowMakesOneReminderPerLeftoverAtNineWithItsLinks() async throws {
        let store = ReminderStore(database: try .inMemory())
        let items = [BriefItem(id: "a", source: .promise, text: "Send the deck to Sam", frameID: 12),
                     BriefItem(id: "b", source: .task, text: "Approve the plan", taskID: "task-1"),
                     BriefItem(id: "c", source: .meeting, text: "Book the room", meetingID: "mtg-1")]
        let now = date(10, 18)
        let made = await BriefLive.remindTomorrow(items, store: store, now: now, calendar: calendar)
        XCTAssertEqual(made, 3)
        let upcoming = Dictionary(uniqueKeysWithValues: try await store.page(.upcoming, now: now).map { ($0.title, $0) })
        XCTAssertEqual(Set(upcoming.keys), ["Send the deck to Sam", "Approve the plan", "Book the room"])
        XCTAssertTrue(upcoming.values.allSatisfy { $0.dueAt == date(11, 9) })
        XCTAssertEqual(upcoming["Send the deck to Sam"]?.frameID, 12)
        XCTAssertEqual(upcoming["Approve the plan"]?.taskID, "task-1")
        XCTAssertEqual(upcoming["Book the room"]?.meetingID, "mtg-1")
        let counts = try await store.counts(now: now)
        XCTAssertEqual(counts.due, 0)
    }

    func testNothingLeftOverMakesNoReminders() async throws {
        let store = ReminderStore(database: try .inMemory())
        let made = await BriefLive.remindTomorrow([], store: store, now: date(10, 18), calendar: calendar)
        XCTAssertEqual(made, 0)
        let counts = try await store.counts(now: date(10, 18))
        XCTAssertEqual(counts.upcoming, 0)
    }

    func testAnItemThatCannotBeStoredDoesNotStopTheRestAndALongTitleIsCut() async throws {
        let store = ReminderStore(database: try .inMemory())
        let items = [BriefItem(id: "empty", source: .promise, text: ""), BriefItem(id: "long", source: .promise, text: String(repeating: "x", count: 500)), BriefItem(id: "ok", source: .promise, text: "Call back")]
        let made = await BriefLive.remindTomorrow(items, store: store, now: date(10, 18), calendar: calendar)
        XCTAssertEqual(made, 2)
        let titles = try await store.page(.upcoming, now: date(10, 18)).map(\.title)
        XCTAssertEqual(titles.map(\.count).sorted(), [9, ReminderStore.maxTitle])
    }
}
