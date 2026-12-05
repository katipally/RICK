@testable import Rick
import Foundation
import RHome
import RStore
import XCTest

@MainActor
final class ReminderFiringTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func center(_ settings: ProactiveSettings = ProactiveSettings()) -> ProactiveCenter {
        var environment = ProactiveEnvironment()
        environment.now = { Self.now }
        return ProactiveCenter(home: nil, settings: { settings }, environment: environment)
    }

    /// Reminders as the scheduler hands them over: claimed at `now`, and still saying the time they were due.
    private func store(_ titles: [String] = ["Call the vet"], dueAfter: TimeInterval = -30, timer: Bool = false) async throws -> (AgendaStore, [AgendaItem]) {
        let store = try Self.agenda()
        return (store, try await Self.claimed(titles, dueAfter: dueAfter, timer: timer, in: store))
    }

    fileprivate static func agenda() throws -> AgendaStore { AgendaStore(writer: try RickDatabase.inMemory().writer) }

    fileprivate static func claimed(_ titles: [String], dueAfter: TimeInterval = -30, timer: Bool = false, in store: AgendaStore) async throws -> [AgendaItem] {
        var due: [AgendaItem] = []
        for (offset, title) in titles.enumerated() {
            let added = try await store.add(AgendaDraft(kind: timer ? .timer : .reminder, title: title, note: "You asked", cadence: .once(now.addingTimeInterval(dueAfter + Double(offset))), chatID: "chat1", taskID: "t1"), now: now.addingTimeInterval(dueAfter - 3_600))
            try await store.markNotified(added.id, at: now)
            due.append(added)
        }
        return due
    }

    private func fire(_ due: [AgendaItem], _ center: ProactiveCenter, _ store: AgendaStore, opened: @escaping @MainActor () -> Void = {}) {
        ReminderFiring.fire(due, at: Self.now, center: center, store: store, openList: opened)
    }

    func testADueReminderBecomesAnUrgentReminderSuggestionWithItsLinksAndAnExpiry() async throws {
        let (store, due) = try await store()
        let s = ReminderFiring.suggestion(for: due[0], notice: try XCTUnwrap(ReminderNotices.make(due, at: Self.now).first), expires: Self.now.addingTimeInterval(ReminderFiring.lifetime))
        XCTAssertEqual(s.kind, .reminder)
        XCTAssertEqual(s.urgency, .urgent)
        XCTAssertEqual(s.title, "Call the vet")
        XCTAssertEqual(s.expires, Self.now.addingTimeInterval(6 * 3_600))
        XCTAssertEqual(s.actions.map(\.id), ["done", "snooze"])
        XCTAssertEqual(s.primary?.id, "done")
        XCTAssertEqual(s.links, Suggestion.Links(chatId: "chat1", taskId: "t1", reminderId: due[0].id))
        _ = store
    }

    func testItBreaksThroughTheDailyBudgetAndTheBootHold() async throws {
        let (store, due) = try await store()
        var quiet = ProactiveSettings()
        quiet.volume = .off
        let c = center(quiet)
        fire(due, c, store)
        XCTAssertEqual(c.current?.kind, .reminder, "an urgent reminder is not counted against, or held by, the limits")
    }

    func testTheRemindersSwitchAndTheMasterSwitchSilenceOnlyThePillAndTheReminderIsNotifiedInstead() async throws {
        let (store, due) = try await store()
        var settings = ProactiveSettings()
        settings.reminders = false
        var notified: [[String]] = []
        let off = center(settings)
        ReminderFiring.fire(due, at: Self.now, center: off, store: store, notify: { reminders, _ in notified.append(reminders.map(\.id)) }, openList: {})
        XCTAssertNil(off.current)
        settings = ProactiveSettings()
        settings.enabled = false
        let master = center(settings)
        ReminderFiring.fire(due, at: Self.now, center: master, store: store, notify: { reminders, _ in notified.append(reminders.map(\.id)) }, openList: {})
        XCTAssertNil(master.current)
        XCTAssertEqual(notified, [due.map(\.id), due.map(\.id)], "a reminder the person set still reaches them")
        let shownNormally = center()
        ReminderFiring.fire(due, at: Self.now, center: shownNormally, store: store, notify: { reminders, _ in notified.append(reminders.map(\.id)) }, openList: {})
        XCTAssertEqual(notified.count, 2, "no fallback when the pill shows")
        let stillDue = try await store.list([.reminder]).filter { $0.isDue(at: Self.now) }
        XCTAssertEqual(stillDue.map(\.id), due.map(\.id), "a silenced reminder stays listed as due in Activity")
    }

    func testDoneAndSnoozeFromTheCardChangeTheStore() async throws {
        let (store, due) = try await store(["One", "Two"])
        let c = center()
        fire(due, c, store)
        let ids = [c.current?.id] + c.queue.map(\.id)
        XCTAssertEqual(ids.count, 2)
        let one = try XCTUnwrap(ids.compactMap { $0 }.first { $0.contains(due[0].id) })
        let two = try XCTUnwrap(ids.compactMap { $0 }.first { $0.contains(due[1].id) })
        await c.perform("done", on: one)
        await c.perform("snooze", on: two)
        let first = try await store.item(due[0].id), second = try await store.item(due[1].id)
        XCTAssertEqual(first?.status, .done)
        XCTAssertEqual(second?.status, .snoozed)
        XCTAssertEqual(second?.nextAt?.timeIntervalSince(Date()).rounded(.up) ?? 0, 3_600, accuracy: 5)
    }

    func testARepeatingOrSnoozedReminderIsANewSuggestionEachTimeSoTheEngineDoesNotCallItADuplicate() async throws {
        let (store, due) = try await store()
        var later = due[0]
        later.nextAt = due[0].nextAt?.addingTimeInterval(7_200)
        let notice = try XCTUnwrap(ReminderNotices.make(due, at: Self.now).first)
        let expires = Self.now.addingTimeInterval(60)
        XCTAssertNotEqual(ReminderFiring.suggestion(for: due[0], notice: notice, expires: expires).id, ReminderFiring.suggestion(for: later, notice: notice, expires: expires).id)
        _ = store
    }

    func testATimerSaysItIsDoneAndItsSuggestionIsRecognisedAsOne() async throws {
        let (_, due) = try await store(["Pasta"], timer: true)
        let notice = try XCTUnwrap(ReminderNotices.make(due, at: Self.now).first)
        XCTAssertEqual(notice.title, "Timer done: Pasta")
        let s = ReminderFiring.suggestion(for: due[0], notice: notice, expires: Self.now.addingTimeInterval(60))
        XCTAssertTrue(s.id.hasPrefix(ReminderFiring.timerIDPrefix + due[0].id))
    }

    func testATimerThatEndedWhileTheMacSleptIsShownAsLateAndNotReadAloudButOneOnTimeIs() async throws {
        let expires = Self.now.addingTimeInterval(60)
        let (_, late) = try await store(["Pasta"], dueAfter: -3_600, timer: true)
        let lateNotice = try XCTUnwrap(ReminderNotices.make(late, at: Self.now).first)
        XCTAssertTrue(lateNotice.late)
        XCTAssertEqual(lateNotice.title, "Timer ended: Pasta")
        XCTAssertTrue(lateNotice.body.hasPrefix("Missed at"))
        let lateSuggestion = ReminderFiring.suggestion(for: late[0], notice: lateNotice, expires: expires)
        XCTAssertFalse(SpokenProactive.isTimer(lateSuggestion))
        XCTAssertNil(SpokenProactive.line(for: lateSuggestion), "it did not just end, so it is not said as if it did, even with the nudge speech switch on")
        let (_, onTime) = try await store(["Pasta"], dueAfter: -(RickLimits.Reminders.lateAfter - 1), timer: true)
        let onTimeNotice = try XCTUnwrap(ReminderNotices.make(onTime, at: Self.now).first)
        XCTAssertFalse(onTimeNotice.late)
        let onTimeSuggestion = ReminderFiring.suggestion(for: onTime[0], notice: onTimeNotice, expires: expires)
        XCTAssertTrue(SpokenProactive.isTimer(onTimeSuggestion))
        XCTAssertEqual(SpokenProactive.line(for: onTimeSuggestion), "Timer done: Pasta")
        let (_, reminder) = try await store(["Call"], dueAfter: -3_600)
        let spoken = ReminderFiring.suggestion(for: reminder[0], notice: try XCTUnwrap(ReminderNotices.make(reminder, at: Self.now).first), expires: expires)
        XCTAssertNil(SpokenProactive.line(for: spoken), "a late reminder is shown and not read either")
    }

    func testManyDueAtOnceAfterASleepBecomeOneRollUpThatOpensTheList() async throws {
        let (store, due) = try await store(["a", "b", "c", "d", "e"], dueAfter: -7_200)
        let c = center()
        var opened = 0
        fire(due, c, store) { opened += 1 }
        XCTAssertEqual(c.current?.title, "5 reminders came due")
        XCTAssertTrue(c.queue.isEmpty)
        XCTAssertEqual(c.current?.primary?.id, "open")
        await c.performPrimary(on: try XCTUnwrap(c.current?.id))
        XCTAssertEqual(opened, 1)
    }

    func testALongTitleAndNothingDueStayBounded() async throws {
        let (store, due) = try await store([String(repeating: "x", count: 200)])
        let c = center()
        fire([], c, store)
        XCTAssertNil(c.current)
        fire(due, c, store)
        XCTAssertLessThanOrEqual(c.current?.title.count ?? 0, 101)
    }
}

@MainActor
final class ReminderPillsTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func setup(_ titles: [String] = ["Call the vet"]) async throws -> (ProactiveCenter, AgendaStore, ReminderPills, [AgendaItem]) {
        var environment = ProactiveEnvironment()
        environment.now = { Self.now }
        let center = ProactiveCenter(home: nil, settings: { ProactiveSettings() }, environment: environment)
        let store = try ReminderFiringTests.agenda()
        let due = try await ReminderFiringTests.claimed(titles, in: store)
        let pills = ReminderPills(center: center, store: store)
        ReminderFiring.fire(due, at: Self.now, center: center, store: store, pills: pills, openList: {})
        return (center, store, pills, due)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    func testCompletingAReminderInActivityTakesItsPillBack() async throws {
        let (center, store, pills, due) = try await setup()
        XCTAssertNotNil(center.current)
        _ = try await store.complete(due[0].id, at: Self.now)
        await pills.sweep()
        XCTAssertNil(center.current)
    }

    func testDismissingDeletingAndSnoozingAlsoTakeItBack() async throws {
        for change in 0..<3 {
            let (center, store, pills, due) = try await setup()
            XCTAssertNotNil(center.current)
            switch change {
            case 0: _ = try await store.setStatus(due[0].id, .dismissed, now: Self.now)
            case 1: _ = try await store.remove(due[0].id)
            default: _ = try await store.snooze(due[0].id, until: Self.now.addingTimeInterval(900), now: Self.now)
            }
            await pills.sweep()
            XCTAssertNil(center.current, "change \(change)")
        }
    }

    func testAReminderThatHasNotChangedKeepsItsPillAndOnlyTheChangedOneGoes() async throws {
        let (center, store, pills, due) = try await setup(["First", "Second"])
        _ = try await store.complete(due[0].id, at: Self.now)
        await pills.sweep()
        XCTAssertEqual(center.current?.links.reminderId, due[1].id, "the other reminder's pill is still up")
        XCTAssertEqual(center.more, 0)
    }

    func testTheChangeNotificationDrivesTheSweepWithoutACall() async throws {
        let (center, store, pills, due) = try await setup()
        pills.start()
        _ = try await store.complete(due[0].id, at: Self.now)
        let gone = await eventually { center.current == nil }
        XCTAssertTrue(gone)
        pills.stop()
    }

    func testAPillWaitingForACalmMomentIsTakenBackToo() async throws {
        var environment = ProactiveEnvironment()
        environment.now = { Self.now }
        environment.fullscreen = { true }
        let center = ProactiveCenter(home: nil, settings: { ProactiveSettings() }, environment: environment)
        let store = try ReminderFiringTests.agenda()
        let reminder = try await ReminderFiringTests.claimed(["Call the vet"], in: store)[0]
        let pills = ReminderPills(center: center, store: store)
        ReminderFiring.fire([reminder], at: Self.now, center: center, store: store, pills: pills, openList: {})
        XCTAssertNil(center.current, "held until the full screen app leaves")
        _ = try await store.complete(reminder.id, at: Self.now)
        await pills.sweep()
        center.tick()
        XCTAssertEqual(center.history.last?.response, "withdrawn")
    }
}
