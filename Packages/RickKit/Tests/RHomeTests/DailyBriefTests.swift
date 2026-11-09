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
    var screen: [BriefItem] = []
    var meetings: [BriefItem] = []
    var tasks: [BriefItem] = []
    var followUps: [BriefItem] = []
    var activity = BriefActivity()
    var reads = 0
    var eventRanges: [DateInterval] = []

    var sources: BriefSources {
        BriefSources(events: { [self] interval in reads += 1; eventRanges.append(interval); return events }, reminders: { [self] _ in reminders }, screenItems: { [self] _ in screen }, meetingItems: { [self] _ in meetings },
                     tasks: { [self] in tasks }, followUps: { [self] _ in followUps }, activity: { [self] _ in activity })
    }

    func builder(calendar: Calendar = utc) -> BriefBuilder { BriefBuilder(sources: sources, calendar: calendar, locale: Locale(identifier: "en_US_POSIX")) }
}

private func item(_ id: String, _ text: String = "", source: BriefItem.Source = .promise, frame: Int64? = nil, task: String? = nil) -> BriefItem {
    BriefItem(id: id, source: source, text: text.isEmpty ? "Item \(id)" : text, frameID: frame, taskID: task)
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
    fakes.screen = [item("s1", frame: 12)]
    brief = await morning(fakes)
    #expect(brief.sectionIDs == ["loose"])
    #expect(brief.rows("loose").first?.actions.map(\.id) == ["frame:12"])

    fakes.screen = []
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
    brief = await morning(fakes, queued: [held("screen-memory")])
    #expect(brief.sectionIDs == ["noticed"])
    #expect(brief.rows("noticed").first?.actions.map(\.id) == ["memory"])
}

@Test func yesterdayAloneIsNotWorthABrief() async {
    let fakes = Fakes()
    fakes.activity = BriefActivity(apps: [.init(name: "Editor", seconds: 5 * 3_600)], meetings: 2)
    let brief = await morning(fakes)
    #expect(!brief.hasContent, "a summary of the day before is not a reason to interrupt")
    fakes.events = [BriefEvent(id: "e1", title: "Standup", start: date(10, 9))]
    let full = await morning(fakes)
    #expect(full.sectionIDs == ["today", "yesterday"], "with something to say, yesterday goes last")
    #expect(full.rows("yesterday").first?.title == "5h Editor, 2 meetings")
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
    fakes.activity = BriefActivity(apps: [.init(name: "Editor", seconds: 3 * 3_600 + 1_200), .init(name: "Browser", seconds: 3_900), .init(name: "Chat", seconds: 120)], meetings: 1, topics: ["invoices", "design review"])
    var brief = await evening(fakes)
    #expect(brief.sectionIDs == ["today"], "an evening with only the day's summary still has something to say")
    #expect(brief.rows("today").first?.title == "3h 20m Editor, 1h 5m Browser, 1 meeting")
    #expect(brief.rows("today").first?.detail == "invoices, design review")
    #expect(brief.count == 1)
    #expect(brief.title == "Your day: 1 thing")

    fakes.screen = [item("s1", "Send the deck")]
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

    fakes.screen = [item("s1", "Send the deck")]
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

@Test func withoutScreenAndMeetingsKeepsCalendarRemindersAndTasksOnly() async {
    let fakes = Fakes()
    fakes.events = [BriefEvent(id: "e", title: "Standup", start: date(10, 9), prep: "Last time: ship it")]
    fakes.reminders = [reminder("r", due: date(10, 10))]
    fakes.screen = [item("s", "From the screen")]
    fakes.meetings = [item("m", "From a meeting", source: .meeting)]
    fakes.tasks = [item("t", "Approve the plan", source: .task, task: "t")]
    fakes.activity = BriefActivity(apps: [.init(name: "Editor", seconds: 5 * 3_600)], meetings: 2)
    let builder = fakes.builder().withoutScreenAndMeetings()
    let brief = builder.build(await builder.gather(.morning, now: date(10, 7)), queued: [])
    #expect(brief.sectionIDs == ["today", "due", "loose"], "no yesterday summary either")
    #expect(brief.rows("today").first?.detail?.plain == "9:00 AM")
    #expect(brief.rows("loose").map(\.title) == ["Approve the plan"])
}

@Test func aQuietDayWithLittleScreenTimeSaysNothingInTheEvening() async {
    let fakes = Fakes()
    fakes.activity = BriefActivity(apps: [.init(name: "Editor", seconds: 200)])
    #expect(await !evening(fakes).hasContent)
    fakes.activity = BriefActivity(apps: [.init(name: "Editor", seconds: 400)])
    #expect(await !evening(fakes).hasContent, "ten minutes is under the line")
}

// MARK: - Caps and shape

@Test func moreThanFiveRowsBecomeFiveAndAMoreRowThatOpensTheTab() async {
    let fakes = Fakes()
    fakes.reminders = (1...8).map { reminder("r\($0)", due: date(10, 8 + $0)) }
    fakes.screen = (1...7).map { item("s\($0)") }
    let brief = await morning(fakes)
    #expect(brief.rows("due").count == 6)
    let more = brief.rows("due").last
    #expect(more?.title == "+3 more")
    #expect(more?.actions.map(\.id) == ["reminders"])
    #expect(brief.rows("loose").last?.actions.map(\.id) == ["time-travel"])
    #expect(brief.rows("loose").count == 6)
    #expect(brief.count == 15, "hidden things still count")
    #expect(brief.title == "Good morning: 15 things")
}

@Test func exactlyFiveRowsGetNoMoreRow() async {
    let fakes = Fakes()
    fakes.screen = (1...5).map { item("s\($0)") }
    let brief = await morning(fakes)
    #expect(brief.rows("loose").count == 5)
    #expect(!brief.rows("loose").contains { $0.id.hasSuffix(".more") })
}

@Test func longTextIsClippedAndTheSameThingFromTwoSourcesShowsOnce() async {
    let fakes = Fakes()
    fakes.screen = [item("s1", String(repeating: "word ", count: 80)), item("s2", "Send the deck")]
    fakes.meetings = [item("m1", "  send  THE deck ", source: .meeting), item("m2", "   ")]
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

@Test func heldSuggestionsKeepTheirWordsAndAnotherBriefIsNeverNestedInOne() async {
    let fakes = Fakes()
    let queued = [held("a", kind: .promise, links: .init(taskId: "t1")), held("b", kind: .reminder, links: .init(reminderId: "r")), held("c", kind: .other, links: .init(frameId: "7")),
                  held("d", kind: .other), held("e", kind: .brief)]
    let rows = await morning(fakes, queued: queued).rows("noticed")
    #expect(rows.map(\.title) == ["Held a", "Held b", "Held c", "Held d"])
    #expect(rows.map { $0.actions.map(\.id) } == [["task:t1"], ["reminders"], ["frame:7"], []])
}

@Test func rowAndActionIDsAreUniqueAcrossTheCard() async {
    let fakes = Fakes()
    fakes.reminders = (1...3).map { reminder("r\($0)", due: date(10, 8 + $0)) }
    fakes.screen = (1...3).map { item("s\($0)", frame: Int64($0)) }
    fakes.events = [BriefEvent(id: "e", title: "Sync", start: date(10, 9))]
    let ids = await morning(fakes).card.sections.flatMap(\.rows).map(\.id)
    #expect(Set(ids).count == ids.count)
}

@Test func actionIDsRoundTrip() {
    let all: [BriefAction] = [.openReminders, .openMemory, .openTimeTravel, .remindTomorrow, .openChat("a:b"), .openFrame(42), .openTask("t-1"), .done(reminder: "rm_ab12")]
    for action in all { #expect(BriefAction(id: action.id) == action, "\(action.id)") }
    for bad in ["", "frame:x", "chat:", "nope", "reminders:1", "done:"] { #expect(BriefAction(id: bad) == nil, "\(bad)") }
}

@Test func takingARowOffRecountsAndAnEmptiedBriefHasNoContent() async {
    let fakes = Fakes()
    fakes.reminders = [reminder("r1", due: date(10, 9)), reminder("r2", due: date(10, 10))]
    let builder = fakes.builder()
    let brief = await morning(fakes)
    let one = builder.removing(row: "reminder.r1", from: brief, now: date(10, 7))
    #expect(one.rows("due").map(\.id) == ["reminder.r2"])
    #expect(one.count == 1 && one.title == "Good morning: 1 thing")
    #expect(builder.removing(row: "nothing", from: brief, now: date(10, 7)) == brief)
    let none = builder.removing(row: "reminder.r2", from: one, now: date(10, 7))
    #expect(!none.hasContent && none.card.isEmpty)
}

@Test func tomorrowMorningIsNineOClockInTheCallersZone() {
    var tokyo = Calendar(identifier: .gregorian)
    tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    let late = date(10, 23, 30, in: tokyo)
    #expect(BriefBuilder.tomorrowMorning(after: late, calendar: tokyo) == date(11, 9, in: tokyo))
    #expect(BriefBuilder.tomorrowMorning(after: date(10, 0), calendar: utc) == date(11, 9))
}

// MARK: - Scheduler

@MainActor
private final class World {
    var now = date(9, 12)
    var settings = ProactiveSettings()
    var calendar = utc
    var available = true
    let fakes = Fakes()
    var performed: [BriefAction] = []
    var url: URL?
    private(set) var center: ProactiveCenter!

    init(persist: Bool = false) {
        if persist { url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-brief-\(UUID().uuidString)/briefs.json") }
        var environment = ProactiveEnvironment()
        environment.now = { [unowned self] in now }
        environment.calendar = utc
        center = ProactiveCenter(home: nil, settings: { [unowned self] in settings }, environment: environment)
        fakes.events = [BriefEvent(id: "e1", title: "Design sync", start: date(10, 11))]
        fakes.screen = [item("s1", "Reply to Sam")]
    }

    func scheduler() -> BriefScheduler {
        BriefScheduler(center: center, builder: fakes.builder(), settings: { [unowned self] in settings }, url: url, now: { [unowned self] in now }, calendar: { [unowned self] in calendar },
                       isAvailable: { [unowned self] in available }, perform: { [unowned self] action, _ in performed.append(action) })
    }

    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) { now = date(day, hour, minute) }
}

@MainActor @Test func theMorningBriefComesAtTheFirstCheckAfterItsTimeAndOnlyOnce() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 5, 59)
    #expect(await scheduler.evaluate() == nil, "before 6:00")
    world.at(10, 6, 1)
    #expect(await scheduler.evaluate() == .morning)
    let posted = world.center.current
    #expect(posted?.id == "brief.morning.2027-03-10")
    #expect(posted?.kind == .brief)
    #expect(posted?.title == "Good morning: 2 things")
    #expect(posted?.expires == date(11, 0), "it lapses at the end of the day")
    #expect(posted?.pattern == "brief:morning")
    #expect(posted?.actions.map(\.id) == ["tomorrow"])
    world.at(10, 9)
    #expect(await scheduler.evaluate(unlocked: true) == nil, "an unlock later the same day adds nothing")
    world.at(11, 6, 5)
    world.center.tick()
    #expect(await scheduler.evaluate() == .morning, "the next day it comes again")
    #expect(world.center.current?.id == "brief.morning.2027-03-11")
}

@MainActor @Test func aMacAsleepThroughTheTimeGetsTheBriefAtWake() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 10, 40)
    world.available = false
    #expect(await scheduler.evaluate() == nil, "asleep or locked")
    world.available = true
    #expect(await scheduler.evaluate() == .morning, "the first moment the Mac is in use")
}

@MainActor @Test func anUnlockCountsEvenWhenThePresenceReadingStillSaysLocked() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 6, 30)
    world.available = false
    #expect(await scheduler.evaluate(unlocked: true) == .morning)
}

@MainActor @Test func theEveningBriefComesAtItsTimeOrTheNextCheckAfter() async {
    let world = World()
    let scheduler = world.scheduler()
    world.fakes.activity = BriefActivity(apps: [.init(name: "Editor", seconds: 7_200)])
    world.at(10, 17, 59)
    #expect(await scheduler.evaluate() == .morning, "morning was still open")
    world.at(10, 18)
    #expect(await scheduler.evaluate() == .evening)
    #expect(world.center.queue.map(\.id) == ["brief.evening.2027-03-10"], "it waits behind the morning pill")
    world.at(10, 21)
    #expect(await scheduler.evaluate() == nil, "once a day")
}

@MainActor @Test func launchingLateInTheDayGivesTheEveningBriefAndSkipsTheMorningOne() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 19, 30)
    #expect(await scheduler.evaluate() == .evening)
    #expect(await scheduler.evaluate() == nil, "no Good morning at night")
    world.at(10, 23, 50)
    #expect(await scheduler.evaluate() == nil)
}

@MainActor @Test func aBriefMissedOvernightIsNotMadeUpTheNextDay() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(11, 7)
    #expect(await scheduler.evaluate() == .morning, "only the new day's morning brief")
    #expect(await scheduler.evaluate() == nil)
}

@MainActor @Test func theSwitchesGovernWhichBriefComes() async {
    let changes: [(inout ProactiveSettings) -> Void] = [{ $0.enabled = false }, { $0.brief = false }, { $0.morningBrief = false }, { $0.eveningBrief = false }, { _ in }]
    for change in changes {
        let world = World()
        change(&world.settings)
        let s = world.settings
        let scheduler = world.scheduler()
        world.at(10, 7)
        #expect(await scheduler.evaluate() == (s.enabled && s.brief && s.morningBrief ? .morning : nil))
        world.at(11, 19)
        #expect(await scheduler.evaluate() == (s.enabled && s.brief && s.eveningBrief ? .evening : nil))
    }
}

@MainActor @Test func turningTheSwitchOffReadsNothing() async {
    let world = World()
    world.settings.enabled = false
    let scheduler = world.scheduler()
    _ = await scheduler.evaluate()
    #expect(world.fakes.reads == 0)
}

@MainActor @Test func theConfiguredMinutesAreHonoured() async {
    let world = World()
    world.settings.morningBriefMinute = 9 * 60 + 30
    let scheduler = world.scheduler()
    world.at(10, 9, 29)
    #expect(await scheduler.evaluate() == nil)
    world.at(10, 9, 30)
    #expect(await scheduler.evaluate() == .morning)
}

@MainActor @Test func aDayWithNothingToSayStaysSilentAndIsLookedAtAgainLater() async {
    let world = World()
    world.fakes.events = []
    world.fakes.screen = []
    let scheduler = world.scheduler()
    world.at(10, 7)
    #expect(await scheduler.evaluate() == nil)
    #expect(world.center.current == nil && world.center.briefQueue.isEmpty && world.center.queue.isEmpty)
    let reads = world.fakes.reads
    world.advance(600)
    world.fakes.screen = [item("late", "Call the landlord")]
    #expect(await scheduler.evaluate() == nil, "inside the 30 minute pause it is not even read")
    #expect(world.fakes.reads == reads)
    world.advance(1_300)
    #expect(await scheduler.evaluate() == .morning, "something turned up, so the day still gets its brief")
}

@MainActor @Test func theHeldQueueIsTakenOnlyWhenABriefIsPosted() async {
    let world = World()
    let scheduler = world.scheduler()
    world.center.submit(held("screen-memory"))
    #expect(world.center.briefQueue.map(\.id) == ["screen-memory"])
    world.at(10, 7)
    #expect(await scheduler.evaluate() == .morning)
    #expect(world.center.briefQueue.isEmpty)
    #expect(world.center.current?.card?.sections.map(\.id).contains("noticed") == true)

    let empty = World()
    empty.fakes.events = []
    empty.fakes.screen = []
    empty.fakes.activity = BriefActivity()
    let quiet = empty.scheduler()
    empty.at(10, 7)
    #expect(await quiet.evaluate() == nil)
    #expect(empty.center.briefQueue.isEmpty)
}

@MainActor @Test func aChangedTimeZoneDoesNotMakeASecondBriefWithinHalfADay() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 10)
    #expect(await scheduler.evaluate() == .morning)
    var auckland = Calendar(identifier: .gregorian)
    auckland.timeZone = TimeZone(identifier: "Pacific/Auckland")!
    world.calendar = auckland
    world.advance(3_600)
    #expect(await scheduler.evaluate() == nil, "new calendar day there, but only an hour later")
    #expect(BriefScheduler.day(world.now, auckland) != BriefScheduler.day(world.now, utc))
    world.advance(13 * 3_600)
    #expect(await scheduler.evaluate() != nil, "a whole new day there, more than 12 hours on")
}

@MainActor @Test func flyingWestDoesNotRepeatTheDayEither() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 8)
    #expect(await scheduler.evaluate() == .morning)
    var honolulu = Calendar(identifier: .gregorian)
    honolulu.timeZone = TimeZone(identifier: "Pacific/Honolulu")!
    world.calendar = honolulu
    world.at(10, 20)
    #expect(BriefScheduler.day(world.now, honolulu) == "2027-03-10")
    #expect(await scheduler.evaluate() == nil, "it is still the 10th there and the morning brief was given")
}

@MainActor @Test func theRecordSurvivesARelaunchAndIsPerKind() async throws {
    let world = World(persist: true)
    world.at(10, 7)
    #expect(await world.scheduler().evaluate() == .morning)
    let url = try #require(world.url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(FileManager.default.fileExists(atPath: url.path))
    let relaunched = world.scheduler()
    world.advance(1_800)
    #expect(await relaunched.evaluate() == nil, "a restart the same morning does not repeat it")
    world.at(10, 18, 5)
    #expect(await relaunched.evaluate() == .evening, "the evening one is its own")
    world.at(11, 7)
    #expect(await world.scheduler().evaluate() == .morning)
}

@MainActor @Test func aBlockedBriefIsDroppedNotRetried() async {
    let world = World()
    let scheduler = world.scheduler()
    world.at(10, 7)
    world.center.submit(Suggestion(id: "brief.morning.2027-03-10", kind: .brief, title: "x", card: SuggestionCard(sections: [.init(id: "a", rows: [.init(id: "r", title: "r")])])))
    world.center.neverForThis(id: "brief.morning.2027-03-10")
    #expect(await scheduler.evaluate() == .morning, "the engine decides, the scheduler marks the day")
    #expect(world.center.current == nil)
    #expect(await scheduler.evaluate() == nil)
}

@MainActor @Test func doneOnAReminderRowRunsTheActionAndTakesTheRowOffTheCard() async {
    let world = World()
    world.fakes.events = []
    world.fakes.screen = []
    world.fakes.reminders = [reminder("r1", due: date(10, 9)), reminder("r2", due: date(10, 10))]
    let scheduler = world.scheduler()
    world.at(10, 7)
    #expect(await scheduler.evaluate() == .morning)
    await world.center.perform("done:r1", on: "brief.morning.2027-03-10")
    #expect(world.performed == [.done(reminder: "r1")])
    #expect(world.center.current?.title == "Good morning: 1 thing")
    #expect(world.center.current?.card?.sections.first?.rows.map(\.id) == ["reminder.r2"])
    await world.center.perform("done:r2", on: "brief.morning.2027-03-10")
    #expect(world.center.current == nil, "nothing left, so the brief goes")
}

@MainActor @Test func openingARowRunsItsActionAndEndsTheBrief() async {
    let world = World()
    world.fakes.screen = [item("s1", "Reply to Sam", frame: 5)]
    let scheduler = world.scheduler()
    world.at(10, 7)
    #expect(await scheduler.evaluate() == .morning)
    await world.center.perform("frame:5", on: "brief.morning.2027-03-10")
    #expect(world.performed == [.openFrame(5)])
    #expect(world.center.current == nil)
}

@MainActor @Test func noRemindTomorrowButtonWhenNothingIsLeftOver() async {
    let world = World()
    world.fakes.screen = []
    let scheduler = world.scheduler()
    world.at(10, 7)
    #expect(await scheduler.evaluate() == .morning)
    #expect(world.center.current?.actions.isEmpty == true)
}
