import Foundation
import Testing
@testable import RChat
import RHome
@testable import RTools
@testable import RToolsCore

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

    @Test func freeSlotsStartNoEarlierThanTheNextQuarterHourAndSkipBusyTime() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        var holiday = event("e3", "Holiday", "today")
        holiday.allDay = true; holiday.end = holiday.start.addingTimeInterval(86_400)
        await h.events.seed(events: [event("e1", "Earlier", "today 9am"), event("e2", "Review", "today 3pm", minutes: 60), holiday])
        let result = try await h.calendarTool.call(arguments: .init(action: .free))
        let lines = result.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("Now: Wed 2026-10-28 14:30.") && lines[0].contains("30 min"))
        #expect(Array(lines[1...2]) == ["Wed 2026-10-28 14:30-15:00 (30 min)", "Wed 2026-10-28 16:00-21:00 (300 min)"])
        #expect(!lines[0...2].joined().contains("09:") && !lines[0...2].joined().contains("08:"))
    }

    @Test func freeSlotsWithNoEndLookAheadAWeekAndAnExplicitEndIsRespected() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let open = try await h.calendarTool.call(arguments: .init(action: .free, minutes: 60))
        let days = open.split(separator: "\n").dropFirst().map { $0.prefix(14) }
        #expect(days.first == "Wed 2026-10-28" && days.last == "Tue 2026-11-03" && Set(days).count == 7)
        let bounded = try await h.calendarTool.call(arguments: .init(action: .free, start: "today", end: "tomorrow", minutes: 60))
        #expect(bounded.split(separator: "\n").dropFirst().map { $0.prefix(14) } == ["Wed 2026-10-28", "Thu 2026-10-29"])
    }

    @Test func freeSlotsLateAtNightWithNoEndOfferTomorrowInsteadOfAnEmptyHeader() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        var late = h
        late.system.now = { testCalendar().date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 22, minute: 18))! }
        let tool = CalendarTool(gate: late.gate, store: late.events, calendar: late.system.calendar, now: late.system.now)
        let open = try await tool.call(arguments: .init(action: .free, start: "today"))
        let lines = open.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("Now: Wed 2026-10-28 22:18.") && lines[1] == "Thu 2026-10-29 08:00-21:00 (780 min)" && lines.count == 7)
        let overToday = try await tool.call(arguments: .init(action: .free, start: "today", end: "today"))
        #expect(overToday.hasSuffix("None in this range; next free: Thu 2026-10-29 08:00-21:00 (780 min); Fri 2026-10-30 08:00-21:00 (780 min); Sat 2026-10-31 08:00-21:00 (780 min)"))
    }

    @Test func freeSlotsOfAPassedRangeAreNeverProposed() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        var late = h
        late.system.now = { testCalendar().date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 20, minute: 47))! }
        let tool = CalendarTool(gate: late.gate, store: late.events, calendar: late.system.calendar, now: late.system.now)
        let tonight = try await tool.call(arguments: .init(action: .free, start: "today", end: "today", minutes: 30))
        #expect(tonight.contains("Now: Wed 2026-10-28 20:47.") && tonight.contains("None in this range; next free: Thu 2026-10-29 08:00-21:00"))
        let tomorrow = try await tool.call(arguments: .init(action: .free, start: "tomorrow", end: "tomorrow", minutes: 60))
        #expect(tomorrow.split(separator: "\n").dropFirst().map(String.init) == ["Thu 2026-10-29 08:00-21:00 (780 min)"])
        let yesterday = try await tool.call(arguments: .init(action: .free, start: "2026-10-27", end: "2026-10-27"))
        #expect(yesterday.contains("None in this range; next free: Thu 2026-10-29"))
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

    @Test func aRepeatingReminderGoesToTheStoreWithItsRepeatAndNeedsADueTime() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let said = try await h.remindersTool.call(arguments: .init(action: .create, due: "tomorrow 9am", title: "Water the houseplants", repeats: .weekly))
        #expect(said == "Created: r1 | [ ] | Water the houseplants | due Thu 2026-10-29 09:00 | repeats weekly | [Reminders]")
        #expect(await h.events.todos.first?.repeats == .weekly && h.presenter.asked.map(\.summary) == ["Add reminder “Water the houseplants” due Thu 2026-10-29 09:00, repeating weekly"])
        #expect(try await h.remindersTool.call(arguments: .init(action: .create, title: "Stretch", repeats: .daily)).contains("repeats needs due"))
        #expect(await h.events.todos.count == 1)
    }

    @Test func remindersCreateOneReminderPerTitleInTheNamedListWithOneCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let said = try await h.remindersTool.call(arguments: .init(action: .create, titles: ["Apples", "Milk", " ", "Rice"], list: "Groceries"))
        let todos = await h.events.todos
        #expect(todos.map(\.title) == ["Apples", "Milk", "Rice"] && todos.allSatisfy { $0.list == "Groceries" })
        #expect(said.hasPrefix("Created 3:\n") && said.components(separatedBy: "\n").count == 4)
        #expect(h.presenter.asked.map(\.summary) == ["Add 3 reminders (Apples, Milk, Rice) to list “Groceries”"])
        _ = try await h.remindersTool.call(arguments: .init(action: .create, title: "Eggs", titles: ["Bread"]))
        #expect(await h.events.todos.map(\.title) == ["Apples", "Milk", "Rice", "Eggs", "Bread"])
    }

    @Test func remindersCreateNeedsATitleOrTitlesAndCapsABatch() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(try await h.remindersTool.call(arguments: .init(action: .create, titles: [" "])).contains("Provide title"))
        let many = (0...RemindersTool.maxBatch).map { "item \($0)" }
        #expect(try await h.remindersTool.call(arguments: .init(action: .create, titles: many)).contains("at most \(RemindersTool.maxBatch)"))
        #expect(await h.events.todos.isEmpty && h.presenter.asked.isEmpty)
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

    @Test func contactsMeGivesTheUsersOwnCardWithoutAQueryAndSaysWhenThereIsNone() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = ContactsTool(gate: h.gate, store: h.contacts)
        #expect(try await tool.call(arguments: .init(action: .me)).contains("No \"Me\" card"))
        await h.contacts.seed(me: ContactItem(name: "Yash Reddy", phones: ["+1 555 0101"], emails: ["yash@example.com", "y@work.com"]))
        #expect(try await tool.call(arguments: .init(action: .me)) == "Me (the user's own card): Yash Reddy | +1 555 0101\nOwn emails: yash@example.com (Me card), y@work.com (Me card)")
        #expect(tool.isReadOnly(.init(action: .me)) && h.presenter.asked.isEmpty)
    }

    @Test func contactsMeFallsBackToTheAppleIDAndLabelsEachSource() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = ContactsTool(gate: h.gate, store: h.contacts)
        await h.contacts.seed(me: ContactItem(name: "Yash Reddy", phones: ["+1 555 0101"]))
        await h.contacts.seed(accounts: [OwnAddress("yash@icloud.com", source: "Apple ID"), OwnAddress("yash@work.com", source: "mail account")])
        #expect(try await tool.call(arguments: .init(action: .me)) == "Me (the user's own card): Yash Reddy | +1 555 0101\nOwn emails: yash@icloud.com (Apple ID), yash@work.com (mail account)")
        await h.contacts.seed(me: ContactItem(name: "Yash", emails: ["Yash@iCloud.com"]))
        #expect(try await tool.call(arguments: .init(action: .me)).hasSuffix("Own emails: Yash@iCloud.com (Me card), yash@work.com (mail account)"))
        await h.contacts.seed(me: nil)
        let noCard = try await tool.call(arguments: .init(action: .me))
        #expect(noCard.hasPrefix("No \"Me\" card is set in Contacts.\nOwn emails: yash@icloud.com (Apple ID)"))
        await h.contacts.seed(accounts: [])
        #expect(try await tool.call(arguments: .init(action: .me)).contains("Ask the user for their address"))
    }

    @Test func contactsMeListsTheEmailsTheUserToldRickAsYourProfileOnceAndBetweenTheCardAndTheAccounts() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let store = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
        let tool = ContactsTool(gate: h.gate, store: h.contacts, memory: store)
        #expect(try await tool.call(arguments: .init(action: .me)).contains("no profile email"))
        let said = "remember my email is yash@home.com"
        let memory = MemoryTool(gate: h.gate, store: store, userWords: said)
        _ = try await memory.call(arguments: .init(action: .profile, text: "Email: Yash@Home.com, y@alt.org"))
        _ = try await memory.call(arguments: .init(action: .profile, text: "Name: Yash"))
        #expect(try await tool.call(arguments: .init(action: .me)) == "No \"Me\" card is set in Contacts.\nOwn emails: Yash@Home.com (your profile), y@alt.org (your profile)")
        await h.contacts.seed(me: ContactItem(name: "Yash", emails: ["card@x.com"]))
        await h.contacts.seed(accounts: [OwnAddress("yash@home.com", source: "Apple ID"), OwnAddress("w@work.com", source: "mail account")])
        #expect(try await tool.call(arguments: .init(action: .me)).hasSuffix("Own emails: card@x.com (Me card), Yash@Home.com (your profile), y@alt.org (your profile), w@work.com (mail account)"))
        #expect(try await ContactsTool(gate: h.gate, store: h.contacts).call(arguments: .init(action: .me)).hasSuffix("Own emails: card@x.com (Me card), yash@home.com (Apple ID), w@work.com (mail account)"))
    }
}
