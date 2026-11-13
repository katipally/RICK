import Foundation
import Testing
@testable import RHome

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func date(_ day: Int, _ hour: Int, _ minute: Int = 0, in calendar: Calendar = utc) -> Date {
    calendar.date(from: DateComponents(year: 2027, month: 3, day: day, hour: hour, minute: minute))!
}

/// What the brief reads, as plain variables a test sets. Counts how often each source was read.
private final class Fakes: @unchecked Sendable {
    var events: [BriefEvent] = []
    var reminders: [BriefReminder] = []
    var meetings: [BriefItem] = []
    var tasks: [BriefItem] = []
    var followUps: [BriefItem] = []
    var activity = BriefActivity()
    var reads = 0
    var eventRanges: [DateInterval] = []

    var sources: BriefSources {
        BriefSources(events: { [self] interval in reads += 1; eventRanges.append(interval); return events }, reminders: { [self] _ in reminders }, meetingItems: { [self] _ in meetings },
                     tasks: { [self] in tasks }, followUps: { [self] _ in followUps }, activity: { [self] _ in activity })
    }

    func builder(calendar: Calendar = utc) -> BriefBuilder { BriefBuilder(sources: sources, calendar: calendar, locale: Locale(identifier: "en_US_POSIX")) }
}

private func item(_ id: String, _ text: String = "", source: BriefItem.Source = .promise, task: String? = nil) -> BriefItem {
    BriefItem(id: id, source: source, text: text.isEmpty ? "Item \(id)" : text, taskID: task)
}

private func reminder(_ id: String, due: Date) -> BriefReminder { BriefReminder(id: id, title: "Reminder \(id)", due: due) }

private func held(_ id: String, kind: Suggestion.Kind = .memory, links: Suggestion.Links = .init()) -> Suggestion {
    Suggestion(id: id, kind: kind, urgency: .low, confidence: 0.7, title: "Held \(id)", links: links, audience: .fyi)
}

private func morning(_ fakes: Fakes, queued: [Suggestion] = [], at now: Date = date(10, 7)) async -> Brief {
    let builder = fakes.builder()
    return builder.build(await builder.gather(.morning, now: now), queued: queued)
}

private func evening(_ fakes: Fakes, queued: [Suggestion] = [], at now: Date = date(10, 18)) async -> Brief {
    let builder = fakes.builder()
    return builder.build(await builder.gather(.evening, now: now), queued: queued)
}

private extension String {
    /// The system's time format joins the digits and AM with a narrow no-break space.
    var plain: String { replacingOccurrences(of: "\u{202F}", with: " ") }
}

private extension Brief {
    var sectionIDs: [String] { card.sections.map(\.id) }
    func rows(_ section: String) -> [SuggestionCard.Row] { card.sections.first { $0.id == section }?.rows ?? [] }
}

// MARK: - Sections

@Test func withNothingToSayNeitherBriefHasContent() async {
    let fakes = Fakes()
    for brief in [await morning(fakes), await evening(fakes)] {
        #expect(!brief.hasContent)
        #expect(brief.card.isEmpty)
        #expect(brief.count == 0)
    }
}

@Test func eachMorningSectionAppearsAloneAndEmptyOnesAreHidden() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "e1", title: "Design sync", start: date(10, 11))]
    var brief = await morning(fakes)
    #expect(brief.sectionIDs == ["today"])
    #expect(brief.rows("today").first?.title == "Design sync")
    #expect(brief.rows("today").first?.detail?.plain == "11:00 AM")
    #expect(brief.count == 1 && brief.hasContent)

    fakes.events = []
    fakes.reminders = [reminder("r1", due: date(10, 15))]
    brief = await morning(fakes)
    #expect(brief.sectionIDs == ["due"])
    #expect(brief.rows("due").first?.actions.map(\.id) == ["done:r1", "reminders"])
    #expect(brief.rows("due").first?.actions.first?.keepsOpen == true)

    fakes.reminders = []
    fakes.tasks = [item("t0", source: .task, task: "task-3")]
    brief = await morning(fakes)
    #expect(brief.sectionIDs == ["loose"])
    #expect(brief.rows("loose").first?.actions.map(\.id) == ["task:task-3"])

    fakes.tasks = [item("t1", source: .task, task: "task-9")]
    fakes.meetings = [item("m1", source: .meeting)]
    brief = await morning(fakes)
    #expect(brief.sectionIDs == ["loose"])
    #expect(brief.rows("loose").map(\.actions.count) == [0, 1], "the meeting item has nowhere to open")
    #expect(brief.count == 2)

    fakes.tasks = []
    fakes.meetings = []
    fakes.followUps = [item("f1", "Sam has not replied", source: .followUp)]
    brief = await morning(fakes)
    #expect(brief.sectionIDs == ["followups"])

    fakes.followUps = []
    brief = await morning(fakes, queued: [held("remembered")])
    #expect(brief.sectionIDs == ["noticed"])
    #expect(brief.rows("noticed").first?.actions.map(\.id) == ["memory"])
}

@Test func yesterdayAloneIsNotWorthABrief() async {
    let fakes = Fakes()
    fakes.activity = BriefActivity(meetings: 2)
    let brief = await morning(fakes)
    #expect(!brief.hasContent, "a summary of the day before is not a reason to interrupt")
    fakes.events = [BriefEvent(id: "e1", title: "Standup", start: date(10, 9))]
    let full = await morning(fakes)
    #expect(full.sectionIDs == ["today", "yesterday"], "with something to say, yesterday goes last")
    #expect(full.rows("yesterday").first?.title == "2 meetings")
    #expect(full.count == 1, "the summary line is not counted")
}

@Test func theMorningListsOverdueRemindersFirstAndMarksThem() async {
    let fakes = Fakes()
    fakes.reminders = [reminder("late", due: date(10, 16)), reminder("old", due: date(8, 12)), reminder("soon", due: date(10, 7, 30))]
    let rows = await morning(fakes).rows("due")
    #expect(rows.map(\.id) == ["reminder.old", "reminder.soon", "reminder.late"])
    #expect(rows[0].detail == "Overdue")
    #expect(rows[1].detail?.plain == "7:30 AM")
}

@Test func allDayEventsComeFirstAndPrepHintsShowUnderTheTime() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "b", title: "Review", start: date(10, 9), prep: "Last time: ship the beta"), BriefEvent(id: "a", title: "Holiday", start: date(10, 0), allDay: true)]
    let rows = await morning(fakes).rows("today")
    #expect(rows.map(\.title) == ["Holiday", "Review"])
    #expect(rows[0].detail == "All day")
    #expect(rows[1].detail?.plain == "9:00 AM · Last time: ship the beta")
}

@Test func eveningShowsTheDaySoFarAndWhatIsLeft() async {
    let fakes = Fakes()
    fakes.activity = BriefActivity(meetings: 1, topics: ["invoices", "design review"])
    var brief = await evening(fakes)
    #expect(brief.sectionIDs == ["today"], "an evening with only the day's summary still has something to say")
    #expect(brief.rows("today").first?.title == "1 meeting")
    #expect(brief.rows("today").first?.detail == "invoices, design review")
    #expect(brief.count == 1)
    #expect(brief.title == "Your day: 1 thing")

    fakes.meetings = [item("s1", "Send the deck")]
    fakes.tasks = [item("t1", "Approve the plan", source: .task, task: "t")]
    fakes.reminders = [reminder("r1", due: date(11, 9))]
    brief = await evening(fakes, queued: [held("q1")])
    #expect(brief.sectionIDs == ["today", "left", "noticed"])
    #expect(brief.rows("left").map(\.id) == ["item.s1", "item.t1", "reminder.r1"])
    #expect(brief.count == 5)
    #expect(brief.title == "Your day: 5 things")
    #expect(brief.leftovers.map(\.id) == ["s1", "t1"], "reminders already are reminders")
}

@Test func eveningListsTomorrowsEventsAfterWhatIsLeft() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "b", title: "Review", start: date(11, 14)), BriefEvent(id: "a", title: "Holiday", start: date(11, 0), allDay: true)]
    var brief = await evening(fakes)
    #expect(fakes.eventRanges == [DateInterval(start: date(11, 0), end: date(12, 0))], "tomorrow, not today")
    #expect(brief.sectionIDs == ["tomorrow"] && brief.hasContent && brief.count == 2)
    #expect(brief.rows("tomorrow").map(\.title) == ["Holiday", "Review"])
    #expect(brief.rows("tomorrow")[1].detail?.plain == "2:00 PM")
    #expect(brief.title == "Your day: 2 things")

    fakes.meetings = [item("s1", "Send the deck")]
    fakes.reminders = [reminder("r1", due: date(11, 9))]
    brief = await evening(fakes)
    #expect(brief.sectionIDs == ["left", "tomorrow"])
    #expect(brief.leftovers.map(\.id) == ["s1"], "an event is not a leftover")
}

@Test func theMorningStillReadsOnlyToday() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "e", title: "Standup", start: date(10, 9))]
    let brief = await morning(fakes)
    #expect(fakes.eventRanges == [DateInterval(start: date(10, 0), end: date(11, 0))])
    #expect(brief.sectionIDs == ["today"])
}

@Test func withoutMeetingsKeepsCalendarRemindersAndTasksOnly() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "e", title: "Standup", start: date(10, 9), prep: "Last time: ship it")]
    fakes.reminders = [reminder("r", due: date(10, 10))]
    fakes.meetings = [item("m", "From a meeting", source: .meeting)]
    fakes.tasks = [item("t", "Approve the plan", source: .task, task: "t")]
    fakes.activity = BriefActivity(meetings: 2)
    let builder = fakes.builder().withoutMeetings()
    let brief = builder.build(await builder.gather(.morning, now: date(10, 7)), queued: [])
    #expect(brief.sectionIDs == ["today", "due", "loose"], "no yesterday summary either")
    #expect(brief.rows("today").first?.detail?.plain == "9:00 AM")
    #expect(brief.rows("loose").map(\.title) == ["Approve the plan"])
}

@Test func aDayWithNoMeetingsSaysNothingInTheEvening() async {
    let fakes = Fakes()
    fakes.activity = BriefActivity(topics: ["invoices"])
    #expect(await !evening(fakes).hasContent)
}

// MARK: - Caps and shape

@Test func moreThanFiveRowsBecomeFiveAndAMoreRowThatOpensTheTab() async {
    let fakes = Fakes()
    fakes.reminders = (1...8).map { reminder("r\($0)", due: date(10, 8 + $0)) }
    fakes.meetings = (1...7).map { item("s\($0)") }
    let brief = await morning(fakes)
    #expect(brief.rows("due").count == 6)
    let more = brief.rows("due").last
    #expect(more?.title == "+3 more")
    #expect(more?.actions.map(\.id) == ["reminders"])
    #expect(brief.rows("loose").last?.actions.isEmpty == true)
    #expect(brief.rows("loose").count == 6)
    #expect(brief.count == 15, "hidden things still count")
    #expect(brief.title == "Good morning: 15 things")
}

@Test func exactlyFiveRowsGetNoMoreRow() async {
    let fakes = Fakes()
    fakes.meetings = (1...5).map { item("s\($0)") }
    let brief = await morning(fakes)
    #expect(brief.rows("loose").count == 5)
    #expect(!brief.rows("loose").contains { $0.id.hasSuffix(".more") })
}

@Test func longTextIsClippedAndTheSameThingFromTwoSourcesShowsOnce() async {
    let fakes = Fakes()
    fakes.meetings = [item("s1", String(repeating: "word ", count: 80)), item("s2", "Send the deck"), item("m1", "  send  THE deck ", source: .meeting), item("m2", "   ")]
    let rows = await morning(fakes).rows("loose")
    #expect(rows.count == 2)
    #expect(rows[0].title.count == BriefBuilder.textLimit && rows[0].title.hasSuffix("…"))
    #expect(rows[1].title == "Send the deck")
}

@Test func theTitleFollowsTheHourAndCount() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "e1", title: "Standup", start: date(10, 9))]
    #expect(await morning(fakes, at: date(10, 7)).title == "Good morning: 1 thing")
    #expect(await morning(fakes, at: date(10, 13)).title == "Good afternoon: 1 thing")
    fakes.events.append(BriefEvent(id: "e2", title: "Lunch", start: date(10, 12)))
    #expect(await morning(fakes).title == "Good morning: 2 things")
}

@Test func heldSuggestionsKeepTheirWords() async {
    let fakes = Fakes()
    let queued = [held("a", kind: .promise, links: .init(taskId: "t1")), held("b", kind: .reminder, links: .init(reminderId: "r")), held("c", kind: .other, links: .init(chatId: "c1")),
                  held("d", kind: .other)]
    let rows = await morning(fakes, queued: queued).rows("noticed")
    #expect(rows.map(\.title) == ["Held a", "Held b", "Held c", "Held d"])
    #expect(rows.map { $0.actions.map(\.id) } == [["task:t1"], ["reminders"], ["chat:c1"], []])
}

@Test func rowAndActionIDsAreUniqueAcrossTheCard() async {
    let fakes = Fakes()
    fakes.reminders = (1...3).map { reminder("r\($0)", due: date(10, 8 + $0)) }
    fakes.meetings = (1...3).map { item("s\($0)") }
    fakes.events = [BriefEvent(id: "e", title: "Sync", start: date(10, 9))]
    let ids = await morning(fakes).card.sections.flatMap(\.rows).map(\.id)
    #expect(Set(ids).count == ids.count)
}

@Test func actionIDsRoundTrip() {
    let all: [BriefAction] = [.openReminders, .openMemory, .remindTomorrow, .openChat("a:b"), .openTask("t-1"), .done(reminder: "rm_ab12")]
    for action in all { #expect(BriefAction(id: action.id) == action, "\(action.id)") }
    for bad in ["", "frame:x", "chat:", "nope", "reminders:1", "done:"] { #expect(BriefAction(id: bad) == nil, "\(bad)") }
}

@Test func tomorrowMorningIsNineOClockInTheCallersZone() {
    var tokyo = Calendar(identifier: .gregorian)
    tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    let late = date(10, 23, 30, in: tokyo)
    #expect(BriefBuilder.tomorrowMorning(after: late, calendar: tokyo) == date(11, 9, in: tokyo))
    #expect(BriefBuilder.tomorrowMorning(after: date(10, 0), calendar: utc) == date(11, 9))
}
