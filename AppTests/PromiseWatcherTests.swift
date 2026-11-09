@testable import Rick
import Foundation
import RHome
import RMeetings
import RStore
import RTimeline
import XCTest

@MainActor
final class PromiseWatcherTests: XCTestCase {
    /// A Wednesday. Friday is 2026-11-06.
    nonisolated private static let now = try! Date("2026-11-04T14:00:00Z", strategy: .iso8601)
    nonisolated private static let friday = try! Date("2026-11-06T10:00:00Z", strategy: .iso8601)
    nonisolated private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// A center past its boot hold, so a normal suggestion above the threshold shows.
    private func center(_ settings: ProactiveSettings = ProactiveSettings()) -> ProactiveCenter {
        var environment = ProactiveEnvironment()
        let clock = Clock(Self.now)
        environment.now = { clock.now }
        let center = ProactiveCenter(home: nil, settings: { settings }, environment: environment)
        clock.now = Self.now.addingTimeInterval(130)
        return center
    }

    private func watcher(_ center: ProactiveCenter, _ store: ReminderStore, on: Bool = true, opened: @escaping @MainActor () -> Void = {}) -> PromiseWatcher {
        PromiseWatcher(center: center, reminders: store, isOn: { on }, openReminders: opened, now: { Self.now }, calendar: { Self.calendar })
    }

    private func item(_ kind: DigestItem.Kind = .promise, text: String = "Send the deck to Sam", quote: String = "I'll send the deck to Sam by Friday", confidence: Double = 0.8,
                      due: Date? = nil, app: String = "Slack", frame: Int64? = 9, seen: Date = now.addingTimeInterval(-3_600)) -> DigestItem {
        DigestItem(id: "i-\(text.hashValue)", kind: kind, text: text, quote: quote, confidence: confidence, due: due, segmentID: 1, frameID: frame, bundleID: "com.example.chat", appName: app, time: seen)
    }

    private func chat(_ what: String = "Send the deck to Sam", quote: String = "I'll send the deck to Sam by Friday", due: Date = friday, confidence: Double = 0.8) -> PromiseCandidate {
        PromiseCandidate(what: what, quote: quote, due: due, source: .chat, confidence: confidence, chatID: "seg-1")
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    // MARK: Screen

    func testAPromiseOnScreenWithAWordTimeIsReadFromWhenItWasSeen() throws {
        let c = try XCTUnwrap(PromiseWatcher.candidate(from: item(), now: Self.now, calendar: Self.calendar))
        XCTAssertEqual(c.due, Self.friday)
        XCTAssertEqual(c.source, .screen)
        XCTAssertEqual(c.origin, "Slack")
        XCTAssertEqual(c.frameID, 9)
        XCTAssertEqual(c.quote, "I'll send the deck to Sam by Friday")
        XCTAssertEqual(try XCTUnwrap(PromiseWatcher.candidate(from: item(.deadline), now: Self.now, calendar: Self.calendar)).due, Self.friday)
    }

    func testADueDayBecomesTenOClockAndAPastOneIsDropped() throws {
        let nov10 = Self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 10))!
        let nov1 = Self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let plain = item(quote: "Deck for Sam", due: nov10)
        XCTAssertEqual(PromiseWatcher.candidate(from: plain, now: Self.now, calendar: Self.calendar)?.due, try Date("2026-11-10T10:00:00Z", strategy: .iso8601))
        XCTAssertNil(PromiseWatcher.candidate(from: item(text: "Deck", quote: "Deck for Sam", due: nov1), now: Self.now, calendar: Self.calendar))
    }

    func testOnlyAConfidentPromiseOrDeadlineWithATimeIsACandidate() {
        for kind in [DigestItem.Kind.person, .project, .openLoop, .error, .other] { XCTAssertNil(PromiseWatcher.candidate(from: item(kind), now: Self.now, calendar: Self.calendar), "\(kind)") }
        XCTAssertNil(PromiseWatcher.candidate(from: item(confidence: 0.59), now: Self.now, calendar: Self.calendar))
        XCTAssertNotNil(PromiseWatcher.candidate(from: item(confidence: 0.6), now: Self.now, calendar: Self.calendar))
        XCTAssertNil(PromiseWatcher.candidate(from: item(quote: "I'll send the deck to Sam"), now: Self.now, calendar: Self.calendar), "no time to remind at")
    }

    func testTheDigestStreamAndTheLastDayBothReachTheEngine() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        let (stream, input) = AsyncStream<[DigestItem]>.makeStream()
        let w = watcher(center, store)
        let older = item(text: "Book the venue", quote: "I'll book the venue on Monday", frame: 4)
        w.start(items: stream, recent: { [older] in [older] })
        input.yield([item()])
        let both = await eventually { center.current != nil && center.queue.count + center.briefQueue.count >= 1 }
        XCTAssertTrue(both)
        w.stop()
        XCTAssertNil(center.current, "stopping takes back what it offered")
    }

    // MARK: Chat

    func testAChatCommitmentIsFoundGroundedAndResolved() throws {
        let words = "Thanks. I'll send the deck to Sam by Friday. Also what's for lunch?"
        let found = PromiseSpotter.heuristic(from: words, now: Self.now, calendar: Self.calendar)
        XCTAssertEqual(found, [.init(task: "Send the deck to Sam by Friday", when: "", quote: "I'll send the deck to Sam by Friday")])
        let candidates = PromiseSpotter.candidates(found, from: words, chatID: "seg-1", confidence: 0.7, now: Self.now, calendar: Self.calendar)
        XCTAssertEqual(candidates.map(\.due), [Self.friday])
        XCTAssertEqual(candidates.first?.chatID, "seg-1")
        XCTAssertEqual(candidates.first?.source, .chat)
    }

    func testAModelFindThatIsNotInTheWordsIsRejected() {
        let words = "I'll send the deck to Sam by Friday."
        func vet(_ found: PromiseSpotter.Found) -> Int { PromiseSpotter.candidates([found], from: words, chatID: nil, confidence: 0.75, now: Self.now, calendar: Self.calendar).count }
        XCTAssertEqual(vet(.init(task: "Send the deck to Sam", when: "by Friday", quote: "I'll send the deck to Sam by Friday")), 1)
        XCTAssertEqual(vet(.init(task: "Send the deck to Sam", when: "by Friday", quote: "I promise to send the deck to Sam by Friday")), 0, "the quote was never said")
        XCTAssertEqual(vet(.init(task: "Wire the money to the landlord", when: "by Friday", quote: "I'll send the deck to Sam by Friday")), 0, "the task rests on other words")
        XCTAssertEqual(vet(.init(task: "Send the deck to Sam", when: "whenever", quote: "I'll send the deck to Sam by Friday")), 1, "a time in the sentence still counts when the model's own words name none")
        XCTAssertEqual(vet(.init(task: "Send the deck to Sam", when: "", quote: "")), 0)
    }

    func testOnlyAFirstPersonCommitmentWithATimeWakesAnything() {
        func may(_ words: String) -> Bool { PromiseSpotter.mayCommit(words, now: Self.now, calendar: Self.calendar) }
        XCTAssertTrue(may("I'll send the deck to Sam by Friday"))
        XCTAssertTrue(may("remind me tomorrow to call the vet"))
        XCTAssertFalse(may("What is the weather tomorrow?"), "no commitment")
        XCTAssertFalse(may("I'll think about it"), "no time")
        XCTAssertFalse(may("I'll share the password: hunter2 tomorrow"), "a secret stays out")
        XCTAssertFalse(may(""))
    }

    func testAQuestionOrAnotherPersonsPromiseIsNotACommitmentByPattern() {
        XCTAssertTrue(PromiseSpotter.heuristic(from: "Will you send the deck by Friday?", now: Self.now, calendar: Self.calendar).isEmpty)
        XCTAssertTrue(PromiseSpotter.heuristic(from: "Sam will send the deck by Friday.", now: Self.now, calendar: Self.calendar).isEmpty)
    }

    // MARK: Meetings

    func testOnlyMyOpenTimedActionItemsOfAMeetingAreCandidates() {
        let items = [MeetingActionItem(id: 1, text: "Send the recap", owner: .me, due: "2026-11-06", status: .open, reminderID: nil),
                     MeetingActionItem(id: 2, text: "Draft the plan by Monday", owner: .me, due: nil, status: .open, reminderID: nil),
                     MeetingActionItem(id: 3, text: "Tidy the notes", owner: .me, due: nil, status: .open, reminderID: nil),
                     MeetingActionItem(id: 4, text: "Book the room", owner: .them, due: "2026-11-06", status: .open, reminderID: nil),
                     MeetingActionItem(id: 5, text: "Ping legal", owner: .me, due: "2026-11-06", status: .dismissed, reminderID: nil),
                     MeetingActionItem(id: 6, text: "Share slides", owner: .me, due: "2026-11-06", status: .reminderAdded, reminderID: "rm_1")]
        let found = PromiseWatcher.candidates(meeting: "m1", title: "Standup", ended: Self.now, items: items, now: Self.now, calendar: Self.calendar)
        XCTAssertEqual(found.map(\.what), ["Send the recap", "Draft the plan by Monday"])
        XCTAssertEqual(found.map(\.due), [Self.friday, try! Date("2026-11-09T10:00:00Z", strategy: .iso8601)])
        XCTAssertEqual(found.first?.meetingID, "m1")
        XCTAssertEqual(found.first?.quote, "Send the recap", "grounded in the action item's own words")
        XCTAssertEqual(found.first?.origin, "Standup")
    }

    func testAFinishedMeetingOffersMyItemsAndYesKeepsTheMeetingLink() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        let w = watcher(center, store)
        await w.considerMeeting(id: "m1", title: "Standup", ended: Self.now, items: [MeetingActionItem(id: 1, text: "Send the recap", owner: .me, due: "2026-11-06", status: .open, reminderID: nil)])
        let shown = try XCTUnwrap(center.current)
        XCTAssertEqual(shown.kind, .promise)
        XCTAssertEqual(shown.links.meetingId, "m1")
        XCTAssertEqual(shown.detail, "From the meeting “Standup”: “Send the recap”")
        await center.perform(PromiseWatcher.yesAction, on: shown.id)
        let live = try await store.live()
        let reminder = try XCTUnwrap(live.first)
        XCTAssertEqual(reminder.meetingID, "m1")
        XCTAssertEqual(reminder.why, "Send the recap")
    }

    // MARK: Suggestion

    func testTheSuggestionNamesWhenWhatAndWhereItWasSeen() throws {
        let c = try XCTUnwrap(PromiseWatcher.candidate(from: item(), now: Self.now, calendar: Self.calendar))
        let s = PromiseWatcher.suggestion(for: c, now: Self.now, calendar: Self.calendar)
        XCTAssertEqual(s.kind, .promise)
        XCTAssertEqual(s.urgency, .normal)
        XCTAssertEqual(s.audience, .needsYou)
        XCTAssertTrue(s.title.hasPrefix("Remind you Fri 10:00"), s.title)
        XCTAssertTrue(s.title.hasSuffix(": Send the deck to Sam?"), s.title)
        XCTAssertEqual(s.detail, "Seen in Slack: “I'll send the deck to Sam by Friday”")
        XCTAssertEqual(s.links, Suggestion.Links(frameId: "9"))
        XCTAssertEqual(s.actions.map(\.id), ["yes", "change"])
        XCTAssertEqual(s.primary?.id, "yes")
        XCTAssertLessThan(try XCTUnwrap(s.expires), Self.friday)
        XCTAssertEqual(s.id, Promises.id(c, calendar: Self.calendar))
    }

    func testUrgentOnlyWithinTwoHoursAndItAlwaysExpiresBeforeItIsDue() throws {
        for (wait, urgency) in [(1_800.0, Suggestion.Urgency.urgent), (7_200, .urgent), (7_260, .normal), (172_800, .normal)] {
            let due = Self.now.addingTimeInterval(wait)
            let s = PromiseWatcher.suggestion(for: chat(due: due), now: Self.now, calendar: Self.calendar)
            XCTAssertEqual(s.urgency, urgency, "\(wait)")
            XCTAssertGreaterThan(try XCTUnwrap(s.expires), Self.now)
            XCTAssertLessThan(try XCTUnwrap(s.expires), due)
        }
    }

    func testTodayShowsJustTheTimeAndALongWayOffShowsTheDate() {
        let today = Self.now.addingTimeInterval(3 * 3_600)
        XCTAssertFalse(PromiseWatcher.whenText(today, now: Self.now, calendar: Self.calendar).contains("Wed"))
        let far = try! Date("2026-12-20T10:00:00Z", strategy: .iso8601)
        XCTAssertTrue(PromiseWatcher.whenText(far, now: Self.now, calendar: Self.calendar).hasPrefix("Dec 20"), PromiseWatcher.whenText(far, now: Self.now, calendar: Self.calendar))
    }

    func testALongSentenceIsCutToOneLine() {
        let line = PromiseWatcher.line("one\ntwo " + String(repeating: "x", count: 300), limit: 20)
        XCTAssertEqual(line.count, 21)
        XCTAssertTrue(line.hasSuffix("…") && !line.contains("\n"))
    }

    // MARK: Yes and Change time

    func testYesMakesTheReminderWithTheQuoteAsWhyAndTheLinks() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        var screen = try XCTUnwrap(PromiseWatcher.candidate(from: item(), now: Self.now, calendar: Self.calendar))
        screen.chatID = "seg-2"
        let w = watcher(center, store)
        await w.offer([screen])
        let shown = try XCTUnwrap(center.current)
        await center.perform("yes", on: shown.id)
        let live = try await store.live()
        let reminder = try XCTUnwrap(live.first)
        XCTAssertEqual(reminder.title, "Send the deck to Sam")
        XCTAssertEqual(reminder.why, "I'll send the deck to Sam by Friday")
        XCTAssertEqual(reminder.dueAt, Self.friday)
        XCTAssertEqual(reminder.frameID, 9)
        XCTAssertEqual(reminder.chatID, "seg-2")
        XCTAssertNil(center.current, "answered")
    }

    func testChangeTimeMakesTheReminderAndOpensTheList() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        var opened = 0
        let w = watcher(center, store, opened: { opened += 1 })
        await w.offer([chat()])
        await center.perform("change", on: try XCTUnwrap(center.current).id)
        let count = try await store.live().count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(opened, 1)
    }

    func testAnAnswerOfNoMakesNothing() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        await watcher(center, store).offer([chat()])
        center.notNow(id: try XCTUnwrap(center.current).id)
        let count = try await store.live().count
        XCTAssertEqual(count, 0)
    }

    // MARK: Not twice

    func testTheSameCommitmentFromAChatAndTheScreenIsOneOffer() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        let w = watcher(center, store)
        await w.offer([chat()])
        await w.offer([try XCTUnwrap(PromiseWatcher.candidate(from: item(text: "send deck to Sam"), now: Self.now, calendar: Self.calendar))])
        XCTAssertNotNil(center.current)
        XCTAssertEqual(center.more + center.briefQueue.count, 0, "the screen's wording of what the chat already offered is not offered again")
        await w.offer([chat("Book the offsite flights", quote: "I'll book the offsite flights by Friday")])
        XCTAssertEqual(center.more + center.briefQueue.count, 1, "a different task on the same day is")
    }

    func testAReminderAlreadyInRicksListIsNeverOffered() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        _ = try await store.add(ReminderDraft(title: "Send the deck to Sam", dueAt: Self.friday), now: Self.now)
        await watcher(center, store).offer([chat(), chat("Send deck to Sam")])
        XCTAssertNil(center.current)
        XCTAssertTrue(center.briefQueue.isEmpty)
    }

    func testAPastOrUngroundedOrUnsureFindIsNeverOffered() async throws {
        let center = center(), store = ReminderStore(database: try .inMemory())
        await watcher(center, store).offer([chat(due: Self.now.addingTimeInterval(-60)), chat(quote: "  "), chat(confidence: 0.4), chat("")])
        XCTAssertNil(center.current)
        XCTAssertTrue(center.briefQueue.isEmpty)
    }

    // MARK: Switches

    func testThePromisesSwitchTheMasterSwitchAndTheWatchersOwnGateKeepItQuiet() async throws {
        let store = ReminderStore(database: try .inMemory())
        var settings = ProactiveSettings()
        settings.promises = false
        let source = center(settings)
        await watcher(source, store).offer([chat()])
        XCTAssertNil(source.current, "the engine drops a promise when its source is off")
        XCTAssertEqual(source.history.last?.reason, "source")
        settings = ProactiveSettings()
        settings.enabled = false
        let master = center(settings)
        await watcher(master, store).offer([chat()])
        XCTAssertNil(master.current)
        let gate = center()
        await watcher(gate, store, on: false).offer([chat()])
        XCTAssertNil(gate.current)
        XCTAssertTrue(gate.history.isEmpty, "nothing was even submitted")
    }
}
