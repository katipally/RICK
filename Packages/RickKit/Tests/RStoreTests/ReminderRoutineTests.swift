import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)
private let utc = TimeZone(identifier: "UTC")!

private func draft(_ title: String = "Call the vet", at due: Date = noon.addingTimeInterval(3600), repeats: RoutineSchedule? = nil) -> RoutineDraft {
    RoutineDraft(name: title, prompt: "You said you would", schedule: repeats ?? .once(due), zone: "UTC", action: .remind, chatID: "c1", meetingID: "m1", taskID: "t1")
}

/// What the scheduler does with due reminders: claim the slot and move on, returning the ones that are to be shown.
@discardableResult
private func surface(_ store: RoutineStore, at now: Date) async throws -> [Routine] {
    var shown: [Routine] = []
    for routine in try await store.dueReminders(now: now) {
        let claimed = try await store.settle(routine.id, slot: routine.nextAt!, next: routine.schedule.next(after: now, in: utc), kind: .ran, note: "", now: now)
        if claimed != nil { shown.append(routine) }
    }
    return shown
}

@Test func aReminderRoundTripsWithItsNoteAndLinks() async throws {
    let store = RoutineStore(database: try .inMemory())
    let added = try await store.add(draft(), now: noon, system: utc)
    #expect(added.id.hasPrefix("r_") && added.action == .remind && added.status == .open && added.notifiedAt == nil && added.completedAt == nil && added.createdAt == noon)
    let read = try #require(try await store.routine(added.id))
    #expect(read == added)
    #expect(read.name == "Call the vet" && read.prompt == "You said you would" && read.chatID == "c1" && read.meetingID == "m1" && read.taskID == "t1")
    #expect(!read.isFollowUp && read.isLive && !read.timer)
}

@Test func aBadReminderIsRefusedBeforeItIsStoredAndALongNoteIsClipped() async throws {
    let store = RoutineStore(database: try .inMemory())
    for title in ["", "   ", "two\nlines", String(repeating: "x", count: RoutineStore.maxTitle + 1)] {
        await #expect(throws: RoutineError.self) { try await store.add(draft(title), now: noon, system: utc) }
    }
    await #expect(throws: RoutineError.self) { try await store.add(draft(repeats: .every(seconds: 5)), now: noon, system: utc) }
    await #expect(throws: RoutineError.self) { try await store.add(draft(at: noon.addingTimeInterval(-1)), now: noon, system: utc) }
    #expect(try await store.list().isEmpty)
    let long = try await store.add(RoutineDraft(name: "x", prompt: String(repeating: "w", count: 5_000), schedule: .once(noon.addingTimeInterval(60)), action: .remind), now: noon, system: utc)
    #expect(long.prompt.count == RoutineStore.maxWhy)
    let noNote = try await store.add(RoutineDraft(name: "no note", prompt: "", schedule: .once(noon.addingTimeInterval(60)), action: .remind), now: noon, system: utc)
    #expect(noNote.prompt.isEmpty, "a reminder needs no reason")
    let titled = try await store.add(draft(String(repeating: "t", count: RoutineStore.maxTitle)), now: noon, system: utc)
    #expect(titled.name.count == RoutineStore.maxTitle, "a reminder keeps its 200 characters though a prompt routine's name stops at 80")
}

@Test func theScopesSplitLiveAndEndedItemsAndPageInOrder() async throws {
    let store = RoutineStore(database: try .inMemory())
    let past = noon.addingTimeInterval(-3600)
    let late = try await store.add(draft("late", at: noon.addingTimeInterval(-600)), now: past, system: utc)
    let soon = try await store.add(draft("soon", at: noon.addingTimeInterval(60)), now: noon, system: utc)
    let far = try await store.add(draft("far", at: noon.addingTimeInterval(86_400)), now: noon, system: utc)
    let gone = try await store.add(draft("gone"), now: noon, system: utc)
    try await store.complete(gone.id, now: noon.addingTimeInterval(5))
    #expect(try await store.page(.due, now: noon).map(\.id) == [late.id])
    #expect(try await store.page(.upcoming, now: noon).map(\.id) == [soon.id, far.id])
    #expect(try await store.page(.upcoming, now: noon, limit: 1, offset: 1).map(\.id) == [far.id])
    #expect(try await store.page(.finished, now: noon).map(\.id) == [gone.id])
    let counts = try await store.counts(now: noon)
    #expect(counts.due == 1 && counts.upcoming == 2 && counts.finished == 1)
    #expect(try await store.soonest(limit: 10).map(\.id) == [late.id, soon.id, far.id])
}

@Test func aDueReminderIsClaimedByExactlyOneCallAndStaysOpenUntilItIsDone() async throws {
    let store = RoutineStore(database: try .inMemory())
    let a = try await store.add(draft("a", at: noon), now: noon.addingTimeInterval(-60), system: utc)
    let b = try await store.add(draft("b", at: noon.addingTimeInterval(30)), now: noon.addingTimeInterval(-60), system: utc)
    _ = try await store.add(draft("later", at: noon.addingTimeInterval(3600)), now: noon, system: utc)
    #expect(try await store.nextDue() == noon)
    #expect(try await surface(store, at: noon.addingTimeInterval(1)).map(\.id) == [a.id])
    #expect(try await surface(store, at: noon.addingTimeInterval(1)).isEmpty)
    #expect(try await store.nextDue() == noon.addingTimeInterval(30))
    let shown = try await surface(store, at: noon.addingTimeInterval(31))
    #expect(shown.map(\.id) == [b.id] && shown[0].nextAt == noon.addingTimeInterval(30), "the reminder handed over still says the time it was due")
    #expect(try await store.nextDue() == noon.addingTimeInterval(3600))
    let surfaced = try #require(try await store.routine(a.id))
    #expect(surfaced.status == .open && surfaced.notifiedAt == noon.addingTimeInterval(1) && surfaced.nextAt == nil && surfaced.isDue(at: noon.addingTimeInterval(2)))
    #expect(try await store.page(.due, now: noon.addingTimeInterval(2)).map(\.id) == [a.id, b.id], "a surfaced reminder is due until the person finishes it, though nothing is scheduled")
}

@Test func remindersMissedWhileAsleepAreClaimedOnceOnReturnInTheOrderTheyWereDue() async throws {
    let store = RoutineStore(database: try .inMemory())
    let first = try await store.add(draft("first", at: noon), now: noon.addingTimeInterval(-3600), system: utc)
    let daily = try await store.add(draft("daily", repeats: .daily(hour: 12, minute: 1, weekdays: [])), now: noon.addingTimeInterval(-3600), system: utc)
    let wake = noon.addingTimeInterval(3 * 86_400)
    let shown = try await surface(store, at: wake)
    #expect(shown.map(\.id) == [first.id, daily.id])
    #expect(shown.allSatisfy { wake.timeIntervalSince($0.nextAt!) > Routine.grace })
    #expect(try await surface(store, at: wake.addingTimeInterval(30)).isEmpty, "three missed days of a daily reminder surface once, not once a day")
    #expect(try await store.routine(daily.id)?.nextAt != nil, "the daily reminder keeps its schedule")
}

@Test func snoozingDefersAReminderAndItSurfacesAgain() async throws {
    let store = RoutineStore(database: try .inMemory())
    let reminder = try await store.add(draft(at: noon), now: noon.addingTimeInterval(-60), system: utc)
    try await surface(store, at: noon)
    try await store.snooze(reminder.id, until: noon.addingTimeInterval(900), now: noon)
    let snoozed = try #require(try await store.routine(reminder.id))
    #expect(snoozed.status == .snoozed && snoozed.nextAt == noon.addingTimeInterval(900) && snoozed.notifiedAt == nil)
    #expect(try await store.page(.upcoming, now: noon).map(\.id) == [reminder.id])
    #expect(try await surface(store, at: noon.addingTimeInterval(899)).isEmpty)
    let again = try await surface(store, at: noon.addingTimeInterval(900))
    #expect(again.map(\.id) == [reminder.id])
    #expect(try await store.routine(reminder.id)?.status == .open)
    await #expect(throws: RoutineError.self) { try await store.snooze("r_none", until: noon) }
    try await store.complete(reminder.id, now: noon)
    await #expect(throws: RoutineError.self) { try await store.snooze(reminder.id, until: noon.addingTimeInterval(60)) }
}

@Test func completingOneTimeEndsItAndARepeatingOneKeepsItsSchedule() async throws {
    let store = RoutineStore(database: try .inMemory())
    let once = try await store.add(draft("once"), now: noon, system: utc)
    let done = try #require(try await store.complete(once.id, now: noon.addingTimeInterval(10)))
    #expect(done.status == .done && done.completedAt == noon.addingTimeInterval(10) && done.nextAt == nil)
    #expect(try await store.complete(once.id, now: noon.addingTimeInterval(20))?.completedAt == noon.addingTimeInterval(10), "done stays done")
    #expect(try await store.complete("r_none") == nil)

    let daily = try await store.add(draft("water", repeats: .daily(hour: 12, minute: 0, weekdays: [])), now: noon.addingTimeInterval(-60), system: utc)
    try await surface(store, at: noon)
    let surfaced = try #require(try await store.routine(daily.id))
    #expect(surfaced.notifiedAt != nil && surfaced.nextAt == noon.addingTimeInterval(86_400))
    let acked = try #require(try await store.complete(daily.id, now: noon.addingTimeInterval(120), system: utc))
    #expect(acked.status == .open && acked.notifiedAt == nil && acked.nextAt == noon.addingTimeInterval(86_400) && acked.isLive, "finishing what was shown leaves tomorrow's reminder as it was")

    let hourly = try await store.add(draft("stretch", repeats: .every(seconds: 3600)), now: noon, system: utc)
    let skipped = try #require(try await store.complete(hourly.id, now: noon.addingTimeInterval(60), system: utc))
    #expect(skipped.nextAt == noon.addingTimeInterval(7200) && skipped.status == .open, "finishing one that has not come up yet skips that time")
}

@Test func dismissAndRemoveLeaveNothingToSurface() async throws {
    let store = RoutineStore(database: try .inMemory())
    let a = try await store.add(draft("a", at: noon.addingTimeInterval(10)), now: noon, system: utc), b = try await store.add(draft("b", at: noon.addingTimeInterval(10)), now: noon, system: utc)
    #expect(try await store.dismiss(a.id, now: noon)?.status == .dismissed)
    #expect(try await store.dismiss(a.id, now: noon) == nil)
    try await store.remove(b.id)
    await #expect(throws: RoutineError.self) { try await store.remove(b.id) }
    #expect(try await surface(store, at: noon.addingTimeInterval(60)).isEmpty)
    #expect(try await store.nextDue() == nil)
    #expect(try await store.page(.finished, now: noon).map(\.id) == [a.id])
    await #expect(throws: RoutineError.self) { try await store.setEnabled(a.id, true, now: noon, system: utc) }
}

@Test func endedItemsAreKeptToALimitAndThousandsOfLiveOnesPage() async throws {
    let database = try RickDatabase.inMemory()
    let store = RoutineStore(database: database)
    let once = String(decoding: try RoutineStore.encoder.encode(RoutineSchedule.once(noon.addingTimeInterval(60))), as: UTF8.self)
    try await database.writer.write { db in
        for index in 0..<2_500 {
            let live = index < RoutineStore.maxActive
            try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, next_at, created_at, updated_at, action, status, completed_at) VALUES (?, ?, '', ?, 'run', 1, ?, ?, ?, 'remind', ?, ?)",
                           arguments: ["rm_\(index)", "t\(index)", once, live ? noon.addingTimeInterval(Double(index + 60)) : nil, noon, noon, live ? "open" : "done", live ? nil : noon.addingTimeInterval(Double(index))])
        }
    }
    #expect(try await store.page(.upcoming, now: noon, limit: 50, offset: 1_940).count == 50)
    await #expect(throws: RoutineError.self) { try await store.add(draft(), now: noon, system: utc) }
    let victim = try await store.dismiss("rm_5", now: noon.addingTimeInterval(9_999))
    #expect(victim != nil)
    #expect(try await store.counts(now: noon).finished == RoutineStore.keptEndedLimit)
    #expect(try await store.page(.finished, now: noon, limit: 1).first?.id == "rm_5", "the newest ended item is the one kept first")
}

@Test func aTimerIsAOnceReminderMarkedAsOne() async throws {
    let store = RoutineStore(database: try .inMemory())
    let timer = try await store.add(RoutineDraft(name: "Eggs", prompt: "", schedule: .once(noon.addingTimeInterval(300)), action: .remind, timer: true), now: noon, system: utc)
    #expect(timer.timer && timer.action == .remind)
    let plain = try await store.add(RoutineDraft(name: "Eggs", prompt: "x", schedule: .once(noon.addingTimeInterval(300)), timer: true), now: noon, system: utc)
    #expect(!plain.timer, "only a reminder can be a timer")
}

@Test func aFollowUpIsAOncePromptLinkedToItsTaskAndIsNotCountedAsARoutine() async throws {
    let store = RoutineStore(database: try .inMemory())
    let followUp = try await store.add(RoutineDraft(name: "Ask how it went", prompt: "Ask how the call went", schedule: .once(noon.addingTimeInterval(3600)), chatID: "c1", taskID: "t1"), now: noon, system: utc)
    #expect(followUp.isFollowUp && followUp.action == .prompt && followUp.taskID == "t1")
    await #expect(throws: RoutineError.self) { try await store.add(RoutineDraft(name: "x", prompt: "y", schedule: .every(seconds: 3600), taskID: "t1"), now: noon, system: utc) }
    let routine = try await store.add(RoutineDraft(name: "Digest", prompt: "p", schedule: .daily(hour: 8, minute: 0, weekdays: []), zone: "UTC"), now: noon.addingTimeInterval(1), system: utc)
    #expect(try await store.list().map(\.id) == [followUp.id, routine.id])
    #expect(try await store.list(promptsOnly: true).map(\.id) == [routine.id], "Spotlight and Shortcuts see routines, not the chat's own follow-ups")
    for number in 0..<RoutineStore.maxRoutines - 1 { _ = try await store.add(RoutineDraft(name: "R\(number)", prompt: "p", schedule: .every(seconds: 3600), zone: "UTC"), now: noon, system: utc) }
    _ = try await store.add(RoutineDraft(name: "another follow-up", prompt: "p", schedule: .once(noon.addingTimeInterval(60)), taskID: "t2"), now: noon, system: utc)
}

@Test func aOncePromptThatRanIsDoneAndAnEditedTimeBringsItBack() async throws {
    let store = RoutineStore(database: try .inMemory())
    let routine = try await store.add(RoutineDraft(name: "Once", prompt: "p", schedule: .once(noon.addingTimeInterval(60)), zone: "UTC"), now: noon, system: utc)
    _ = try await store.settle(routine.id, slot: noon.addingTimeInterval(60), next: nil, kind: .ran, note: "", now: noon.addingTimeInterval(61))
    let ran = try #require(try await store.routine(routine.id))
    #expect(ran.status == .done && ran.completedAt == noon.addingTimeInterval(61) && ran.nextAt == nil)
    #expect(try await store.page(.finished, now: noon).map(\.id) == [routine.id])
    let again = RoutineDraft(name: "Once", prompt: "p", schedule: .once(noon.addingTimeInterval(7200)), zone: "UTC")
    let revived = try await store.update(routine.id, again, now: noon.addingTimeInterval(100), system: utc)
    #expect(revived.status == .open && revived.completedAt == nil && revived.nextAt == noon.addingTimeInterval(7200))
}

@Test func editingAReminderThatAlreadyCameUpKeepsItsPastTime() async throws {
    let store = RoutineStore(database: try .inMemory())
    let reminder = try await store.add(draft("water", at: noon.addingTimeInterval(60)), now: noon, system: utc)
    try await surface(store, at: noon.addingTimeInterval(120))
    let renamed = try await store.update(reminder.id, draft("drink water", at: noon.addingTimeInterval(60)), now: noon.addingTimeInterval(300), system: utc)
    #expect(renamed.name == "drink water" && renamed.notifiedAt != nil, "a rename neither fails on the time that passed nor forgets that it is waiting")
}

@Test func theIndexesServeDueAndListing() async throws {
    let database = try RickDatabase.inMemory()
    let plan = try await database.writer.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM routines WHERE enabled = 1 AND next_at <= ? AND action = 'remind' ORDER BY next_at LIMIT 5", arguments: [noon]).map { $0["detail"] as String }.joined(separator: " ")
            + " " + Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM routines WHERE status IN ('open', 'snoozed') ORDER BY next_at IS NULL, next_at, id LIMIT 5").map { $0["detail"] as String }.joined(separator: " ")
    }
    #expect(plan.contains("routines_due") && plan.contains("routines_live"))
}
