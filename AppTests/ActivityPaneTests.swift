@testable import Rick
import Foundation
import RCore
import RStore
import XCTest

@MainActor
final class ActivityPaneTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func store() throws -> AgendaStore { AgendaStore(writer: try RickDatabase.inMemory().writer) }

    func testSectionsRunActivityAndMemory() {
        XCTAssertEqual(ActivitySection.allCases, [.activity, .memory])
    }

    func testNothingLoadsAsEmptyAndWithoutAStoreStaysEmpty() async throws {
        let model = ActivityModel(store: try store())
        XCTAssertFalse(model.loaded)
        await model.load()
        XCTAssertTrue(model.loaded && model.isEmpty && model.error == nil)
        let bare = ActivityModel(store: nil)
        await bare.load()
        XCTAssertTrue(bare.loaded && bare.isEmpty)
    }

    func testItemsLandInTheirPartsAndWatchesSitApart() async throws {
        let store = try store(), now = start
        let model = ActivityModel(store: store, now: { now })
        let soon = try await store.add(AgendaDraft(kind: .reminder, title: "Call mom", cadence: .once(now.addingTimeInterval(3_600))), now: now.addingTimeInterval(-60))
        let watch = try await store.add(AgendaDraft(kind: .watch, title: "Desk price", note: "Tell me when it drops under $300", cadence: .every(seconds: 3_600)), now: now)
        let done = try await store.add(AgendaDraft(kind: .timer, title: "Tea", cadence: .once(now.addingTimeInterval(60))), now: now)
        _ = try await store.complete(done.id, at: now)
        await model.load()
        XCTAssertEqual(model.scheduled.map(\.id), [soon.id])
        XCTAssertEqual(model.watching.map(\.id), [watch.id])
        XCTAssertEqual(model.ended.map(\.id), [done.id])
        XCTAssertTrue(model.due.isEmpty)
        XCTAssertEqual(model.nextDueAt, soon.nextAt)
    }

    func testPauseResumeSnoozeAndRemoveGoThroughTheStore() async throws {
        let store = try store(), now = start
        let model = ActivityModel(store: store, now: { now })
        let item = try await store.add(AgendaDraft(kind: .watch, title: "Desk price", note: "Tell me when it drops under $300", cadence: .every(seconds: 3_600)), now: now)
        await model.setPaused(item, true)
        let paused = try await store.item(item.id)
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(model.watching.first?.status, .paused, "the change reloads the list")
        await model.setPaused(item, false)
        let resumed = try await store.item(item.id)
        XCTAssertEqual(resumed?.status, .open)
        let reminder = try await store.add(AgendaDraft(kind: .reminder, title: "Stretch", cadence: .once(now.addingTimeInterval(600))), now: now)
        await model.snooze(reminder, .hour)
        let snoozed = try await store.item(reminder.id)
        XCTAssertEqual(snoozed?.nextAt, now.addingTimeInterval(3_600))
        await model.remove(item)
        let removed = try await store.item(item.id)
        XCTAssertNil(removed)
        XCTAssertTrue(model.watching.isEmpty)
    }

    func testRemovingAFollowUpReleasesItsTask() async throws {
        let store = try store(), now = start
        var released: [TaskID] = []
        let model = ActivityModel(store: store, release: { released.append($0) }, now: { now })
        let item = try await store.add(AgendaDraft(kind: .followUp, title: "Check the build", note: "Look at CI", cadence: .once(now.addingTimeInterval(600)), taskID: "t1"), now: now)
        await model.remove(item)
        XCTAssertEqual(released, ["t1"])
    }

    func testTomorrowMorningIsNineTheNextDayInTheGivenCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let evening = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 6, hour: 22, minute: 40)))
        let until = SnoozeChoice.tomorrow.until(from: evening, calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: until), DateComponents(day: 7, hour: 9, minute: 0))
        XCTAssertEqual(SnoozeChoice.hour.until(from: evening, calendar: calendar), evening.addingTimeInterval(3_600))
    }

    func testThePreviewListsTheNextRunsAndNothingForAPastMoment() {
        let line = ActivityModel.preview(.every(seconds: 3600), in: utc, after: start)
        XCTAssertTrue(try XCTUnwrap(line).hasPrefix("Next: "))
        XCTAssertNil(ActivityModel.preview(.once(start.addingTimeInterval(-60)), in: utc, after: start))
    }

    func testTheLinesSayWhatHappenedInPlainWords() async throws {
        let store = try store(), now = start
        var item = try await store.add(AgendaDraft(kind: .watch, title: "Desk price", note: "Tell me when it drops under $300", cadence: .every(seconds: 3_600), zone: "UTC"), now: now)
        XCTAssertTrue(ActivityModel.watchLine(item).hasSuffix(", not checked yet"))
        item.outcomeAt = now
        XCTAssertTrue(ActivityModel.watchLine(item).contains(", checked "))
        item.status = .paused
        XCTAssertTrue(ActivityModel.watchLine(item).hasSuffix(", paused"))
        XCTAssertEqual(ActivityModel.nextLine(item, system: utc), "Off")
        item.status = .dismissed
        XCTAssertEqual(ActivityModel.nextLine(item, system: utc), "Dismissed")
        XCTAssertEqual(WatchOutcome.needsAttention.title, "Needs a look")
    }

    func testTheFormMakesTheCadenceItDescribesAndStartsFromTheItem() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let store = try store()
        let every = try await store.add(AgendaDraft(kind: .reminder, title: "Water", cadence: .every(seconds: 7_200)), now: start)
        var form = ReminderForm(every, calendar: calendar)
        XCTAssertEqual(form.kind, .every)
        XCTAssertEqual(form.amount, 2)
        XCTAssertEqual(form.unit, .hours)
        XCTAssertEqual(form.cadence(calendar: calendar), .every(seconds: 7_200))
        let daily = try await store.add(AgendaDraft(kind: .reminder, title: "Standup", cadence: .daily(hour: 9, minute: 30, weekdays: [2, 6]), zone: "UTC"), now: start)
        form = ReminderForm(daily, calendar: calendar)
        XCTAssertFalse(form.isFollowUp)
        XCTAssertEqual(form.cadence(calendar: calendar), .daily(hour: 9, minute: 30, weekdays: [2, 6]))
        let followUp = try await store.add(AgendaDraft(kind: .followUp, title: "Check the build", note: "Look at CI", cadence: .once(start.addingTimeInterval(600)), taskID: "t1"), now: start)
        XCTAssertTrue(ReminderForm(followUp, calendar: calendar).isFollowUp)
        form.name = "   "
        XCTAssertFalse(form.canSave)
    }

    func testVeryLongTitlesAreKeptWhole() async throws {
        let store = try store(), now = start
        let model = ActivityModel(store: store, now: { now })
        let long = String(repeating: "x", count: 80)
        _ = try await store.add(AgendaDraft(kind: .watch, title: long, note: "Check the page", cadence: .every(seconds: 3_600)), now: now)
        await model.load()
        XCTAssertEqual(model.watching.first?.title, long)
    }
}
