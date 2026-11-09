@testable import Rick
import Foundation
import RStore
import XCTest

@MainActor
final class RemindersModelTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func model(due: Int = 0, upcoming: Int = 0) async throws -> (RemindersModel, ReminderStore) {
        let store = ReminderStore(database: try .inMemory())
        for index in 0..<due { _ = try await store.add(ReminderDraft(title: "due \(index)", dueAt: Self.now.addingTimeInterval(-Double(index + 1))), now: Self.now.addingTimeInterval(-9_999)) }
        for index in 0..<upcoming { _ = try await store.add(ReminderDraft(title: "next \(index)", dueAt: Self.now.addingTimeInterval(Double(index + 1) * 60)), now: Self.now) }
        return (RemindersModel(store: store, now: { Self.now }), store)
    }

    func testAnEmptyListLoadsAsEmptyNotAsFailed() async throws {
        let (model, _) = try await model()
        XCTAssertFalse(model.isLoaded)
        await model.refresh()
        XCTAssertTrue(model.isLoaded && model.isEmpty)
        XCTAssertNil(model.failure)
    }

    func testThousandsLoadOnePageAtATimeAndKeepTheirPlaceOnRefresh() async throws {
        let (model, _) = try await model(upcoming: RemindersModel.pageSize * 3 + 7)
        await model.refresh()
        XCTAssertEqual(model.upcoming.items.count, RemindersModel.pageSize)
        XCTAssertEqual(model.upcoming.total, RemindersModel.pageSize * 3 + 7)
        model.loadMore(.upcoming)
        for _ in 0..<200 where model.upcoming.items.count == RemindersModel.pageSize { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.upcoming.items.count, RemindersModel.pageSize * 2)
        await model.refresh()
        XCTAssertEqual(model.upcoming.items.count, RemindersModel.pageSize * 2, "a change does not scroll the list back to the first page")
        XCTAssertEqual(Set(model.upcoming.items.map(\.id)).count, model.upcoming.items.count)
    }

    func testDoneSnoozeAndDeleteMoveRowsBetweenTheParts() async throws {
        let (model, store) = try await model(due: 3)
        await model.refresh()
        XCTAssertEqual(model.due.total, 3)
        let ids = model.due.items.map(\.id)
        try await model.complete(ids[0])
        XCTAssertEqual(model.due.total, 2)
        XCTAssertEqual(model.finished.items.map(\.id), [ids[0]])
        try await model.snooze(ids[1], .hour)
        XCTAssertEqual(model.due.total, 1)
        XCTAssertEqual(model.upcoming.items.first?.status, .snoozed)
        try await model.delete(ids[2])
        XCTAssertTrue(model.due.items.isEmpty)
        let gone = try await store.reminder(ids[2])
        XCTAssertNil(gone)
    }

    func testTomorrowMorningIsNineTheNextDayInTheGivenCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let evening = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 6, hour: 22, minute: 40)))
        let until = SnoozeChoice.tomorrow.until(from: evening, calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: until), DateComponents(day: 7, hour: 9, minute: 0))
        XCTAssertEqual(SnoozeChoice.hour.until(from: evening, calendar: calendar), evening.addingTimeInterval(3_600))
    }
}
