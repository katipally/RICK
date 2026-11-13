import Foundation
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct RecordToolTests {
    func event(_ id: String, _ title: String, _ start: String, minutes: Int = 30, location: String = "", calendar: String = "Work") -> EventItem {
        let date = try! DateParser(calendar: testCalendar(), now: testNow()).parse(start).start
        return EventItem(id: id, title: title, start: date, end: date.addingTimeInterval(Double(minutes) * 60), location: location, calendar: calendar)
    }

    @Test func listsTodayCompactly() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: [event("e1", "Standup", "today 9am", location: "Room 4"), event("e2", "Lunch", "tomorrow noon")])
        #expect(try await h.calendarTool.call(arguments: .init(action: .list)) == "e1 | Wed 2026-10-28 09:00-09:30 | Standup | @Room 4 | [Work]")
        let week = try await h.calendarTool.call(arguments: .init(action: .list, start: "this week"))
        #expect(week.contains("Lunch") && week.contains("Standup"))
        #expect(try await h.calendarTool.call(arguments: .init(action: .list, start: "next week")) == "No events in that range.")
    }

    @Test func aCappedRangeSaysHowManyMoreThereAre() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: [event("e1", "Standup", "today 9am")])
        await h.events.capLeaving(42)
        let result = try await h.calendarTool.call(arguments: .init(action: .list))
        #expect(result.hasSuffix("\n(42 more, narrow the range)") && result.contains("Standup"))
    }

    @Test func searchesTitleLocationAndNotesAcrossAWideRange() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: [event("e1", "Dentist", "2026-12-01T10:00"), event("e2", "Team sync", "tomorrow 10am", location: "Dentist office")])
        let found = try await h.calendarTool.call(arguments: .init(action: .search, query: "dentist"))
        #expect(found.contains("e1") && found.contains("e2"))
        #expect(try await h.calendarTool.call(arguments: .init(action: .search, query: "zzz")) == "No matching events.")
        #expect(try await h.calendarTool.call(arguments: .init(action: .search)).contains("query"))
    }

    @Test func createDefaultsToOneHourAndAllDayForDates() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        _ = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "Dentist"))
        _ = try await h.calendarTool.call(arguments: .init(action: .create, start: "2026-10-30", title: "Trip", location: "Austin"))
        _ = try await h.calendarTool.call(arguments: .init(action: .create, start: "2026-10-30", end: "2026-11-01", title: "Offsite"))
        let items = await h.events.items
        #expect(items[0].end.timeIntervalSince(items[0].start) == 3600 && !items[0].allDay)
        #expect(items[1].allDay && testCalendar().compact(items[1].end, time: false) == "Fri 2026-10-30")
        #expect(testCalendar().compact(items[2].end, time: false) == "Sun 2026-11-01")
    }

    @Test func createRejectsBadInputBeforeAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let cases: [CalendarArguments] = [
            .init(action: .create, start: "tomorrow 3pm"), .init(action: .create, title: "x"),
            .init(action: .create, start: "banana", title: "x"), .init(action: .create, start: "tomorrow 3pm", end: "tomorrow 2pm", title: "x")
        ]
        for args in cases { #expect(try await h.calendarTool.call(arguments: args).isEmpty == false) }
        #expect(h.presenter.asked.isEmpty && h.log.statuses == [.failed, .failed, .failed, .failed])
        #expect(await h.events.items.isEmpty)
    }

    @Test func updateKeepsDurationAndNeedsAChange() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        await h.events.seed(events: [event("e1", "Dentist", "tomorrow 3pm", minutes: 90)])
        let moved = try await h.calendarTool.call(arguments: .init(action: .update, start: "friday 10am", id: "e1"))
        #expect(moved.contains("Fri 2026-10-30 10:00-11:30"))
        #expect(try await h.calendarTool.call(arguments: .init(action: .update, id: "e1")).contains("Nothing to change"))
        #expect(try await h.calendarTool.call(arguments: .init(action: .update, title: "x")).contains("id"))
        #expect(try await h.calendarTool.call(arguments: .init(action: .update, id: "nope", title: "x")).contains("No event"))
        #expect(h.presenter.asked.count == 1)
    }

    @Test func deleteNamesTheEventInTheApproval() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        await h.events.seed(events: [event("e1", "Dentist", "tomorrow 3pm")])
        let result = try await h.calendarTool.call(arguments: .init(action: .delete, id: "e1"))
        #expect(result.hasPrefix("Deleted:") && h.presenter.asked[0].summary.contains("Dentist"))
        #expect(await h.events.items.isEmpty)
    }

    /// With an undo journal, a workspace file write skips the card; calendar and reminder writes are not in the workspace and must still ask.
    @Test func createsAskBeforeWritingEvenWithAnUndoJournal() async throws {
        let h = Harness([.allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        _ = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "Dentist"))
        _ = try await h.remindersTool.call(arguments: .init(action: .create, due: "tomorrow 9am", title: "Call"))
        #expect(h.presenter.asked.map(\.tool) == ["calendar", "reminders"])
        #expect(h.presenter.asked.allSatisfy { !$0.inWorkspace })
    }

    @Test func deniedCreateWritesNothing() async throws {
        let h = Harness([.deny, .deny], journal: true)
        defer { h.cleanUp() }
        _ = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "ready"))
        _ = try await h.remindersTool.call(arguments: .init(action: .create, title: "ready"))
        #expect(h.presenter.asked.count == 2)
        let (items, todos, calls) = (await h.events.items, await h.events.todos, await h.events.calls)
        #expect(items.isEmpty && todos.isEmpty && !calls.contains { $0.hasPrefix("add") })
    }

    @Test func permissionErrorsAreCompactResultsNotCrashes() async throws {
        struct Denied: EventStoring {
            func events(from: Date, to: Date) async throws -> [EventItem] { throw ChatError.unavailable("Calendar access is off for Rick. Enable it in System Settings > Privacy & Security > Calendars, then ask again.") }
            func event(id: String) async throws -> EventItem { fatalError() }
            func addEvent(_ change: EventChange) async throws -> EventItem { fatalError() }
            func editEvent(id: String, _ change: EventChange) async throws -> EventItem { fatalError() }
            func removeEvent(id: String) async throws {}
            func reminders(includeDone: Bool) async throws -> [ReminderItem] { [] }
            func reminder(id: String) async throws -> ReminderItem { fatalError() }
            func addReminder(_ change: ReminderChange) async throws -> ReminderItem { fatalError() }
            func editReminder(id: String, _ change: ReminderChange) async throws -> ReminderItem { fatalError() }
            func removeReminder(id: String) async throws {}
        }
        let h = Harness()
        defer { h.cleanUp() }
        let tool = CalendarTool(gate: h.gate, store: Denied(), calendar: testCalendar(), now: { testNow() })
        let result = try await tool.call(arguments: .init(action: .list))
        #expect(result.contains("System Settings") && result.count < 160)
        #expect(h.log.statuses == [.failed])
    }

    @Test func remindersCreateWithDueAndListSoonestFirst() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let created = try await h.remindersTool.call(arguments: .init(action: .create, due: "today 6pm", title: "Call mom"))
        #expect(created == "Created: r1 | [ ] | Call mom | due Wed 2026-10-28 18:00 | [Reminders]")
        _ = try await h.remindersTool.call(arguments: .init(action: .create, due: "tomorrow", title: "Pay rent"))
        await h.events.seed(reminders: await h.events.todos + [ReminderItem(id: "r9", title: "Someday", done: false), ReminderItem(id: "r8", title: "Old", due: testNow().addingTimeInterval(-86_400), done: true)])
        let all = try await h.remindersTool.call(arguments: .init(action: .list)).components(separatedBy: "\n")
        #expect(all.count == 3 && all[0].contains("Call mom") && (all[1].contains("Pay rent") && all[1].contains("due Thu 2026-10-29")) && all[2].contains("Someday"))
        #expect(try await h.remindersTool.call(arguments: .init(action: .list, due: "today")).contains("Call mom"))
        #expect(try await h.remindersTool.call(arguments: .init(action: .list, due: "today")).contains("Pay rent") == false)
        #expect(try await h.remindersTool.call(arguments: .init(action: .list, done: true)).contains("Old"))
        #expect(h.presenter.asked.map(\.summary) == ["Add reminder “Call mom” due Wed 2026-10-28 18:00", "Add reminder “Pay rent” due Thu 2026-10-29"])
    }

    @Test func remindersCompleteSearchAndDelete() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        await h.events.seed(reminders: [ReminderItem(id: "r1", title: "Call mom"), ReminderItem(id: "r2", title: "Buy milk", notes: "oat")])
        #expect(try await h.remindersTool.call(arguments: .init(action: .search, query: "OAT")).contains("Buy milk"))
        #expect(try await h.remindersTool.call(arguments: .init(action: .update, id: "r1", done: true)).contains("[x]"))
        #expect(try await h.remindersTool.call(arguments: .init(action: .delete, id: "r2")).hasPrefix("Deleted:"))
        #expect(try await h.remindersTool.call(arguments: .init(action: .list)) == "No reminders.")
        #expect(try await h.remindersTool.call(arguments: .init(action: .search)).contains("query"))
        #expect(try await h.remindersTool.call(arguments: .init(action: .create)).contains("title"))
        #expect(h.presenter.asked.map(\.key) == ["reminders.update", "reminders.delete#destructive"])
    }

    @Test func contactsAreReadOnlyAndCompact() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.contacts.seed([ContactItem(name: "Mom Reddy", phones: ["+1 555 0100"], emails: ["mom@example.com"]), ContactItem(name: "Tom", organization: "Acme")])
        let tool = ContactsTool(gate: h.gate, store: h.contacts)
        #expect(try await tool.call(arguments: .init(query: "mom")) == "Mom Reddy | +1 555 0100 | mom@example.com")
        #expect(try await tool.call(arguments: .init(query: "tom")) == "Tom | Acme")
        #expect(try await tool.call(arguments: .init(query: "zed")) == "No matching contacts.")
        #expect(try await tool.call(arguments: .init(query: " ")).contains("query"))
        #expect(h.presenter.asked.isEmpty)
    }
}
