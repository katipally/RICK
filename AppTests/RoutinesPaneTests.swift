@testable import Rick
import Foundation
import RChat
import RCore
import RStore
import XCTest

@MainActor
final class RoutinesPaneTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    private func draft(_ name: String = "Morning", prompt: String = "Read my calendar", schedule: RoutineSchedule = .every(seconds: 3600), check: RoutineCheck? = nil) -> RoutineDraft {
        RoutineDraft(name: name, prompt: prompt, schedule: schedule, zone: "UTC", check: check)
    }

    func testSectionsRunRoutinesOneTimeMeetingsMemory() {
        XCTAssertEqual(RoutinesSection.allCases, [.routines, .oneTime, .meetings, .memory])
    }

    func testNoRoutinesLoadsAsEmptyAndWithoutAStoreStaysEmpty() async throws {
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()))
        XCTAssertFalse(model.loaded)
        await model.load()
        XCTAssertTrue(model.loaded && model.routines.isEmpty && model.error == nil)
        let bare = RoutinesModel(store: nil)
        await bare.load()
        XCTAssertTrue(bare.loaded && bare.routines.isEmpty)
        let saved = await bare.add(draft())
        XCTAssertTrue(saved, "with no store there is nothing to refuse, and nothing is kept")
    }

    func testAddingSwitchingRunningAndRemovingGoThroughTheStore() async throws {
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()))
        let saved = await model.add(draft())
        XCTAssertTrue(saved)
        await model.load()
        let routine = try XCTUnwrap(model.routines.first)
        await model.setEnabled(routine, false)
        XCTAssertEqual(model.routines.first?.enabled, false)
        await model.runNow(routine)
        XCTAssertNotNil(model.error, "a switched-off routine cannot run now, and the pane says so")
        await model.setEnabled(routine, true)
        await model.runNow(routine)
        XCTAssertNil(model.error)
        await model.remove(routine)
        XCTAssertTrue(model.routines.isEmpty)
    }

    func testARefusedRoutineSaysWhyAndIsNotKept() async throws {
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()))
        let saved = await model.add(draft(""))
        XCTAssertFalse(saved)
        XCTAssertEqual(model.error, "A routine name takes 1 to 80 characters on one line.")
        await model.load()
        XCTAssertTrue(model.routines.isEmpty)
    }

    func testAFullListLoadsAndAddingOneMoreIsRefused() async throws {
        let store = RoutineStore(database: try .inMemory())
        for number in 0..<RoutineStore.maxRoutines { _ = try await store.add(draft("R\(number)"), now: .now, system: utc) }
        let model = RoutinesModel(store: store)
        await model.load()
        XCTAssertEqual(model.routines.count, RoutineStore.maxRoutines)
        let saved = await model.add(draft("one more"))
        XCTAssertFalse(saved)
        XCTAssertNotNil(model.error)
    }

    func testTheLinesSayWhatHappenedInPlainWords() async throws {
        let database = try RickDatabase.inMemory()
        let store = RoutineStore(database: database), tasks = TaskStore(database: database)
        let plain = try await store.add(draft("plain"), now: .now, system: utc)
        let watched = try await store.add(draft("watched", check: .fileChanged(path: "/tmp/budget.csv")), now: .now, system: utc)
        XCTAssertEqual(RoutinesModel.lastLine(plain), "Has not run yet")
        _ = try await store.settle(watched.id, slot: .now, next: .now.addingTimeInterval(3600), kind: .quiet, note: "Nothing changed.", now: .now)
        let quiet = try await store.routine(watched.id)!
        XCTAssertTrue(RoutinesModel.lastLine(quiet).hasPrefix("Quiet check, no change"))
        let task = try await tasks.create(TaskRecord(origin: Routine.origin, goal: "g"), events: [.taskCreated(goal: "g", origin: Routine.origin)])
        let run = try await store.settle(plain.id, slot: .now, next: .now.addingTimeInterval(3600), kind: .ran, note: "", now: .now)!
        try await store.attach(run, task: task.id)
        var latest = try await store.routine(plain.id)!
        XCTAssertTrue(RoutinesModel.lastLine(latest).hasPrefix("Running now"))
        _ = try await tasks.update(task.id) { $0.status = .failed; $0.outcome = .interrupted; return [] }
        latest = try await store.routine(plain.id)!
        XCTAssertTrue(RoutinesModel.lastLine(latest).hasPrefix("Interrupted"))
        _ = try await tasks.update(task.id) { $0.status = .failed; $0.outcome = .limitReached; return [] }
        latest = try await store.routine(plain.id)!
        XCTAssertTrue(RoutinesModel.lastLine(latest).hasPrefix("Stopped at its limit"))
        try await store.setEnabled(plain.id, false)
        latest = try await store.routine(plain.id)!
        XCTAssertEqual(RoutinesModel.nextLine(latest), "Off")
        XCTAssertTrue(RoutinesModel.nextLine(watched).hasPrefix("Next run "))
    }

    private final class Delegate: TaskDelegating, @unchecked Sendable {
        var briefs: [(brief: String, userWords: String)] = []
        var running: Set<TaskID> { [] }
        func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary {
            briefs.append((brief, userWords))
            return BackgroundSummary(id: "t1", title: "t", status: .running, progress: "", updatedAt: .now)
        }
        func list() async -> [BackgroundSummary] { [] }
        func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
        func steer(_ id: TaskID, _ text: String) async throws {}
        func stop(_ id: TaskID) async throws {}
    }

    func testRunNowWithMeStartsTheRoutinePromptAsATaskThePersonIsHereForAndGrantsNoWords() async throws {
        let delegate = Delegate()
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()), delegate: { delegate })
        _ = await model.add(draft("Mail", prompt: "Send the weekly report to Bob"))
        let routine = try XCTUnwrap(model.added, "a saved routine is offered a run with the person")
        await model.runWithMe(routine)
        XCTAssertEqual(delegate.briefs.map(\.brief), ["Mail\n\nSend the weekly report to Bob"])
        XCTAssertEqual(delegate.briefs.map(\.userWords), [""], "a routine's prompt never counts as the person's words")
        XCTAssertEqual(model.started, "Mail")
        XCTAssertNil(model.error)
    }

    func testRunNowWithMeSaysSoWhenNoTaskCanStart() async throws {
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()))
        _ = await model.add(draft())
        await model.runWithMe(try XCTUnwrap(model.added))
        XCTAssertEqual(model.error, "Rick cannot start a task right now.")
        XCTAssertNil(model.started)
    }

    func testABlockedRunSaysSoOnTheRoutineRow() async throws {
        let database = try RickDatabase.inMemory()
        let store = RoutineStore(database: database), tasks = TaskStore(database: database)
        let routine = try await store.add(draft(), now: .now, system: utc)
        let line = try XCTUnwrap(BlockedRun.note(["Send mail to Bob"]))
        let task = try await tasks.create(TaskRecord(origin: Routine.origin, goal: "g", status: .completed, outcome: .completed, report: line + "\n\nNot sent."), events: [.taskCreated(goal: "g", origin: Routine.origin)])
        let run = try await store.settle(routine.id, slot: .now, next: .now.addingTimeInterval(3600), kind: .ran, note: "", now: .now)!
        try await store.attach(run, task: task.id)
        let latest = try await store.routine(routine.id)!
        XCTAssertTrue(RoutinesModel.lastLine(latest).hasPrefix("Blocked, needs approval"))
        XCTAssertEqual(latest.lastRun?.taskBlocked, line)
    }

    func testVeryLongTextStaysWithinTheStoreLimitsAndIsKeptWhole() async throws {
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()))
        let long = String(String(repeating: "Check the quarterly numbers and summarise them. ", count: 120).prefix(5900)).trimmingCharacters(in: .whitespaces)
        let saved = await model.add(draft(String(repeating: "N", count: 80), prompt: long))
        XCTAssertTrue(saved)
        await model.load()
        XCTAssertEqual(model.routines.first?.prompt, long)
    }

    func testTheFormMakesTheDraftItDescribes() {
        var form = RoutineForm()
        form.name = "  Walk  "; form.prompt = "Remind me"
        form.kind = .every; form.amount = 3; form.unit = .hours
        XCTAssertEqual(form.draft().schedule, .every(seconds: 10_800))
        form.kind = .daily; form.days = [6, 2]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        form.time = calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 17, minute: 30))!
        form.pinZone = true
        let daily = form.draft(calendar: calendar)
        XCTAssertEqual(daily.schedule, .daily(hour: 17, minute: 30, weekdays: [2, 6]))
        XCTAssertEqual(daily.zone, "Europe/Berlin")
        form.runWhenMissed = false; form.watching = true; form.path = "~/Budget.csv"
        let watched = form.draft(calendar: calendar)
        XCTAssertEqual(watched.missed, .skip)
        XCTAssertEqual(watched.check, .fileChanged(path: NSHomeDirectory() + "/Budget.csv"))
        form.watching = false
        XCTAssertNil(form.draft().check)
        XCTAssertNil(RoutineForm().draft().zone)
    }

    func testTheFormMakesCalendarAndTaskChecksOnlyWhileTheQuietCheckIsOn() {
        var form = RoutineForm()
        form.name = "Agenda"; form.prompt = "Read it"; form.watch = .calendar; form.lookAheadHours = 48
        XCTAssertNil(form.draft().check)
        form.watching = true
        XCTAssertEqual(form.draft().check, .calendarChanged(hours: 48))
        form.watch = .tasks
        XCTAssertEqual(form.draft().check, .taskFinished)
    }

    func testAQuietCheckThatCouldNotReadItsSourceSaysWhy() async throws {
        let store = RoutineStore(database: try .inMemory())
        let routine = try await store.add(draft("agenda", check: .calendarChanged(hours: 24)), now: .now, system: utc)
        _ = try await store.settle(routine.id, slot: .now, next: .now.addingTimeInterval(3600), kind: .quiet, note: "Calendar access is off for Rick, so nothing was checked.", now: .now)
        let line = RoutinesModel.lastLine(try await store.list()[0])
        XCTAssertTrue(line.hasPrefix("Quiet check, no change: Calendar access is off"))
    }

    func testTheDotSaysHowARunEnded() async throws {
        let database = try RickDatabase.inMemory()
        let store = RoutineStore(database: database), tasks = TaskStore(database: database)
        let routine = try await store.add(draft(), now: .now, system: utc)
        _ = try await store.settle(routine.id, slot: .now, next: .now.addingTimeInterval(3600), kind: .quiet, note: "", now: .now)
        var latest = try await store.routine(routine.id)!
        XCTAssertEqual(RoutinesModel.health(latest.lastRun!), .quiet)
        let task = try await tasks.create(TaskRecord(origin: Routine.origin, goal: "g"), events: [.taskCreated(goal: "g", origin: Routine.origin)])
        let run = try await store.settle(routine.id, slot: .now.addingTimeInterval(7200), next: .now.addingTimeInterval(9000), kind: .ran, note: "", now: .now)!
        try await store.attach(run, task: task.id)
        latest = try await store.routine(routine.id)!
        XCTAssertEqual(RoutinesModel.health(latest.lastRun!), .running)
        _ = try await tasks.update(task.id) { $0.status = .completed; $0.outcome = .completed; return [] }
        latest = try await store.routine(routine.id)!
        XCTAssertEqual(RoutinesModel.health(latest.lastRun!), .ok)
        _ = try await tasks.update(task.id) { $0.status = .failed; $0.outcome = .interrupted; return [] }
        latest = try await store.routine(routine.id)!
        XCTAssertEqual(RoutinesModel.health(latest.lastRun!), .failed)
        XCTAssertEqual(RoutinesModel.outcome(latest.lastRun!, check: nil), "Interrupted")
    }

    func testEditingASavedRoutineStartsFromWhatItDoesAndKeepsItsOwnZone() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let saved = RoutineDraft(name: "Agenda", prompt: "Read it", schedule: .daily(hour: 8, minute: 30, weekdays: [2, 4]), zone: "Europe/Berlin", missed: .skip, check: .calendarChanged(hours: 48))
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()))
        _ = await model.add(saved)
        let routine = try XCTUnwrap(model.added)
        var form = RoutineForm(routine, calendar: calendar)
        XCTAssertEqual(form.draft(calendar: calendar), saved, "an untouched form describes the routine as it is, even in another zone")
        form.name = "Agenda 2"
        let updated = await model.update(routine, form.draft(calendar: calendar))
        XCTAssertTrue(updated)
        await model.load()
        XCTAssertEqual(model.routines.first?.name, "Agenda 2")
        XCTAssertEqual(model.routines.first?.zone, "Europe/Berlin")
        _ = await model.add(draft("Often", schedule: .every(seconds: 5_400)))
        XCTAssertEqual(RoutineForm(try XCTUnwrap(model.added), calendar: calendar).draft(calendar: calendar).schedule, .every(seconds: 5_400), "an interval that is not whole hours is shown in minutes")
    }

    func testPlainWordsGoToRickAsATaskThePersonIsHereFor() async throws {
        let delegate = Delegate()
        let words = "Every weekday at 9, brief me on my calendar"
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()), delegate: { delegate })
        let asked = await model.ask(words)
        XCTAssertTrue(asked)
        XCTAssertTrue(try XCTUnwrap(delegate.briefs.first).brief.hasPrefix(words))
        XCTAssertTrue(try XCTUnwrap(delegate.briefs.first).brief.contains("schedule tool"))
        XCTAssertEqual(model.asked, words)
        let bare = RoutinesModel(store: nil)
        let refused = await bare.ask(words)
        XCTAssertFalse(refused)
        XCTAssertEqual(bare.error, "Rick cannot start a task right now.")
    }

    func testThePreviewListsTheNextRunsAndNothingForAPastMoment() {
        let now = Date.now
        let line = RoutinesModel.preview(.every(seconds: 3600), in: utc, after: now)
        XCTAssertTrue(try XCTUnwrap(line).hasPrefix("Next: "))
        XCTAssertNil(RoutinesModel.preview(.once(now.addingTimeInterval(-60)), in: utc, after: now))
    }

    func testStartedAndAskedNoticesClearThemselves() async throws {
        let model = RoutinesModel(store: RoutineStore(database: try .inMemory()), delegate: { Delegate() })
        model.noticeLifetime = .milliseconds(30)
        _ = await model.add(draft("Mail"))
        await model.runWithMe(try XCTUnwrap(model.added))
        XCTAssertEqual(model.started, "Mail")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.started)
        _ = await model.ask("every day at 9 brief me")
        XCTAssertNotNil(model.asked)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.asked)
    }

    func testAFileWatchNeedsAnExistingFile() {
        var form = RoutineForm()
        XCTAssertNil(form.problem, "no check, nothing to validate")
        form.watching = true; form.watch = .file
        XCTAssertNotNil(form.problem)
        form.path = "/no/such/file-\(UUID().uuidString)"
        XCTAssertNotNil(form.problem)
        form.path = NSTemporaryDirectory()
        XCTAssertNil(form.problem)
        form.watch = .calendar; form.path = ""
        XCTAssertNil(form.problem)
    }
}
