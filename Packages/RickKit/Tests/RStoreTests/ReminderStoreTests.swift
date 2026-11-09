import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)
private let utc = TimeZone(identifier: "UTC")!

private func draft(_ title: String = "Call the vet", at due: Date = noon.addingTimeInterval(3600), recurrence: RoutineSchedule? = nil) -> ReminderDraft {
    ReminderDraft(title: title, dueAt: due, recurrence: recurrence, why: "You said you would", frameID: 42, chatID: "c1", meetingID: "m1", taskID: "t1")
}

@Test func aReminderRoundTripsWithItsWhyAndLinks() async throws {
    let store = ReminderStore(database: try .inMemory())
    let added = try await store.add(draft(), now: noon)
    #expect(added.id.hasPrefix("rm_") && added.status == .open && added.notifiedAt == nil && added.completedAt == nil && added.createdAt == noon)
    let read = try #require(try await store.reminder(added.id))
    #expect(read == added)
    #expect(read.title == "Call the vet" && read.why == "You said you would" && read.frameID == 42 && read.chatID == "c1" && read.meetingID == "m1" && read.taskID == "t1")
    #expect(try await store.reminder("rm_none") == nil)
}

@Test func aBadReminderIsRefusedBeforeItIsStored() async throws {
    let store = ReminderStore(database: try .inMemory())
    for title in ["", "   ", "two\nlines", String(repeating: "x", count: ReminderStore.maxTitle + 1)] {
        await #expect(throws: RoutineError.self) { try await store.add(draft(title), now: noon) }
    }
    await #expect(throws: RoutineError.self) { try await store.add(draft(recurrence: .once(noon.addingTimeInterval(60))), now: noon) }
    await #expect(throws: RoutineError.self) { try await store.add(draft(recurrence: .every(seconds: 5)), now: noon) }
    #expect(try await store.live().isEmpty)
    let long = try await store.add(ReminderDraft(title: "x", dueAt: noon, why: String(repeating: "w", count: 5_000)), now: noon)
    #expect(long.why.count == ReminderStore.maxWhy)
}

@Test func theScopesSplitLiveAndEndedRemindersAndPageInOrder() async throws {
    let store = ReminderStore(database: try .inMemory())
    let late = try await store.add(draft("late", at: noon.addingTimeInterval(-600)), now: noon)
    let soon = try await store.add(draft("soon", at: noon.addingTimeInterval(60)), now: noon)
    let far = try await store.add(draft("far", at: noon.addingTimeInterval(86_400)), now: noon)
    let gone = try await store.add(draft("gone"), now: noon)
    try await store.complete(gone.id, now: noon.addingTimeInterval(5))
    #expect(try await store.page(.due, now: noon).map(\.id) == [late.id])
    #expect(try await store.page(.upcoming, now: noon).map(\.id) == [soon.id, far.id])
    #expect(try await store.page(.upcoming, now: noon, limit: 1, offset: 1).map(\.id) == [far.id])
    #expect(try await store.page(.finished, now: noon).map(\.id) == [gone.id])
    let counts = try await store.counts(now: noon)
    #expect(counts.due == 1 && counts.upcoming == 2 && counts.finished == 1)
    #expect(try await store.live().map(\.id) == [late.id, soon.id, far.id])
}

@Test func aDueReminderIsClaimedByExactlyOneCall() async throws {
    let store = ReminderStore(database: try .inMemory())
    let a = try await store.add(draft("a", at: noon), now: noon.addingTimeInterval(-60))
    let b = try await store.add(draft("b", at: noon.addingTimeInterval(30)), now: noon.addingTimeInterval(-60))
    _ = try await store.add(draft("later", at: noon.addingTimeInterval(3600)), now: noon)
    #expect(try await store.nextDue() == noon)
    #expect(try await store.claimDue(now: noon.addingTimeInterval(1)).map(\.id) == [a.id])
    #expect(try await store.claimDue(now: noon.addingTimeInterval(1)).isEmpty)
    #expect(try await store.nextDue() == noon.addingTimeInterval(30))
    let claimed = try await store.claimDue(now: noon.addingTimeInterval(31))
    #expect(claimed.map(\.id) == [b.id] && claimed[0].notifiedAt == noon.addingTimeInterval(31))
    #expect(try await store.nextDue() == noon.addingTimeInterval(3600))
    #expect(try await store.reminder(a.id)?.status == .open, "a surfaced reminder stays open until it is done")
}

@Test func remindersMissedWhileAsleepAreClaimedOnceOnReturnInTheOrderTheyWereDue() async throws {
    let store = ReminderStore(database: try .inMemory())
    let first = try await store.add(draft("first", at: noon), now: noon.addingTimeInterval(-3600))
    let daily = try await store.add(draft("daily", at: noon.addingTimeInterval(60), recurrence: .daily(hour: 12, minute: 1, weekdays: [])), now: noon.addingTimeInterval(-3600))
    let wake = noon.addingTimeInterval(3 * 86_400)
    let claimed = try await store.claimDue(now: wake)
    #expect(claimed.map(\.id) == [first.id, daily.id])
    #expect(claimed.allSatisfy { wake.timeIntervalSince($0.dueAt) > Reminder.grace })
    #expect(try await store.claimDue(now: wake.addingTimeInterval(86_400)).isEmpty, "three missed days of a daily reminder surface once, not once a day")
}

@Test func snoozingDefersAReminderAndItSurfacesAgainAsOpen() async throws {
    let store = ReminderStore(database: try .inMemory())
    let reminder = try await store.add(draft(at: noon), now: noon.addingTimeInterval(-60))
    _ = try await store.claimDue(now: noon)
    try await store.snooze(reminder.id, until: noon.addingTimeInterval(900))
    let snoozed = try #require(try await store.reminder(reminder.id))
    #expect(snoozed.status == .snoozed && snoozed.dueAt == noon.addingTimeInterval(900) && snoozed.notifiedAt == nil)
    #expect(try await store.claimDue(now: noon.addingTimeInterval(899)).isEmpty)
    let again = try await store.claimDue(now: noon.addingTimeInterval(900))
    #expect(again.map(\.id) == [reminder.id] && again[0].status == .open)
    await #expect(throws: RoutineError.self) { try await store.snooze("rm_none", until: noon) }
    try await store.complete(reminder.id, now: noon)
    await #expect(throws: RoutineError.self) { try await store.snooze(reminder.id, until: noon.addingTimeInterval(60)) }
}

@Test func completingOneTimeEndsItAndARecurringOneMovesToItsNextTime() async throws {
    let store = ReminderStore(database: try .inMemory())
    let once = try await store.add(draft("once"), now: noon)
    let done = try #require(try await store.complete(once.id, now: noon.addingTimeInterval(10)))
    #expect(done.status == .done && done.completedAt == noon.addingTimeInterval(10))
    #expect(try await store.complete(once.id, now: noon.addingTimeInterval(20))?.completedAt == noon.addingTimeInterval(10), "done stays done")
    #expect(try await store.complete("rm_none") == nil)

    let daily = try await store.add(draft("water", at: noon, recurrence: .daily(hour: 12, minute: 0, weekdays: [])), now: noon.addingTimeInterval(-60))
    _ = try await store.claimDue(now: noon)
    let next = try #require(try await store.complete(daily.id, now: noon.addingTimeInterval(120), zone: utc))
    #expect(next.status == .open && next.dueAt == noon.addingTimeInterval(86_400) && next.notifiedAt == nil && next.completedAt == noon.addingTimeInterval(120))

    let hourly = try await store.add(draft("stretch", at: noon, recurrence: .every(seconds: 3600)), now: noon)
    let after = try #require(try await store.complete(hourly.id, now: noon.addingTimeInterval(7_300), zone: utc))
    #expect(after.dueAt == noon.addingTimeInterval(7_300 + 3600))
}

@Test func dismissAndRemoveLeaveNothingToSurface() async throws {
    let store = ReminderStore(database: try .inMemory())
    let a = try await store.add(draft("a", at: noon), now: noon), b = try await store.add(draft("b", at: noon), now: noon)
    #expect(try await store.dismiss(a.id, now: noon)?.status == .dismissed)
    #expect(try await store.dismiss(a.id, now: noon) == nil)
    #expect(try await store.remove(b.id) == true)
    #expect(try await store.remove(b.id) == false)
    #expect(try await store.claimDue(now: noon.addingTimeInterval(1)).isEmpty)
    #expect(try await store.nextDue() == nil)
    #expect(try await store.page(.finished, now: noon).map(\.id) == [a.id])
}

@Test func endedRemindersAreKeptToALimitAndThousandsOfLiveOnesPage() async throws {
    let database = try RickDatabase.inMemory()
    let store = ReminderStore(database: database)
    try await database.writer.write { db in
        for index in 0..<2_500 {
            try db.execute(sql: "INSERT INTO reminders (id, title, due_at, why, status, created_at, completed_at) VALUES (?, ?, ?, '', ?, ?, ?)",
                           arguments: ["rm_\(index)", "t\(index)", noon.addingTimeInterval(Double(index)), index < 2_000 ? "open" : "done", noon, index < 2_000 ? nil : noon.addingTimeInterval(Double(index))])
        }
    }
    #expect(try await store.page(.upcoming, now: noon, limit: 50, offset: 1_940).count == 50)
    await #expect(throws: RoutineError.self) { try await store.add(draft(), now: noon) }
    let victim = try await store.dismiss("rm_5", now: noon.addingTimeInterval(9_999))
    #expect(victim != nil)
    #expect(try await store.counts(now: noon).finished == ReminderStore.keptEndedLimit)
    #expect(try await store.page(.finished, now: noon, limit: 1).first?.id == "rm_5", "the newest ended reminder is the one kept first")
}

@Test func theMigrationCreatesTheIndexesThatServeDueAndListing() async throws {
    let database = try RickDatabase.inMemory()
    let plan = try await database.writer.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM reminders WHERE status IN ('open', 'snoozed') AND notified_at IS NULL AND due_at <= ? ORDER BY due_at, id LIMIT 5", arguments: [noon]).map { $0["detail"] as String }.joined(separator: " ")
    }
    #expect(plan.contains("reminders_unfired"))
}
