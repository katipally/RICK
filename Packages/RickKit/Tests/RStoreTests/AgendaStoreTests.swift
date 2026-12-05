import Foundation
import GRDB
import Testing
@testable import RStore

private let noon = try! Date("2026-12-04T12:00:00Z", strategy: .iso8601)

private func watch(_ title: String = "Price", every seconds: Int = 3600, hours: ActiveHours? = nil) -> AgendaDraft {
    AgendaDraft(kind: .watch, title: title, note: "Check the price", cadence: .every(seconds: seconds), zone: "UTC", activeHours: hours)
}

struct AgendaStoreTests {
    @Test func aSlotIsClaimedOnceAndTheItemMovesOnItsGrid() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let item = try await agenda.add(watch(), now: noon)
        let slot = try #require(item.nextAt)
        #expect(slot == noon.addingTimeInterval(3600))
        let first = try await agenda.claim(item.id, slot: slot, attempt: 0, now: slot)
        let second = try await agenda.claim(item.id, slot: slot, attempt: 0, now: slot)
        #expect(first != nil && second == nil, "the unique slot key lets one claim win")
        #expect(try await agenda.item(item.id)?.nextAt == slot.addingTimeInterval(3600))
        #expect(try await agenda.openRuns() == 1)
    }

    @Test func aSlotMissedWhileAsleepRunsOnceAndTheNextTimeComesFromNow() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let item = try await agenda.add(watch(), now: noon)
        let slot = try #require(item.nextAt), woke = slot.addingTimeInterval(30 * 86_400 + 600)
        #expect(try await agenda.due(at: woke, limit: 50).count == 1)
        _ = try #require(try await agenda.claim(item.id, slot: slot, attempt: 0, now: woke))
        let next = try #require(try await agenda.item(item.id)?.nextAt)
        #expect(next > woke && next.timeIntervalSince(woke) <= 3600, "one run for a month asleep, then back on the grid")
        #expect(try await agenda.due(at: woke, limit: 50).isEmpty)
    }

    @Test func recoverRequeuesACrashedFirstAttemptOnceAndNeverAgain() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let item = try await agenda.add(watch(), now: noon)
        let slot = try #require(item.nextAt)
        let run = try #require(try await agenda.claim(item.id, slot: slot, attempt: 0, now: slot))
        try await agenda.started(run: run.id, task: "t_gone")
        let again = try await agenda.recover(now: slot.addingTimeInterval(60), isLive: { _ in false })
        #expect(again.count == 1 && again.first?.attempt == 1 && again.first?.slotAt == slot)
        #expect(try await agenda.runs(of: item.id, limit: 5).map(\.state) == [.claimed, .crashed])
        let twice = try await agenda.recover(now: slot.addingTimeInterval(120), isLive: { _ in false })
        #expect(twice.isEmpty, "a second attempt that dies is not tried a third time")
        #expect(try await agenda.item(item.id)?.taskID == "t_gone", "a watch names the task of its latest run")
    }

    @Test func recoverLeavesALiveRunAlone() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let item = try await agenda.add(watch(), now: noon)
        let slot = try #require(item.nextAt)
        let run = try #require(try await agenda.claim(item.id, slot: slot, attempt: 0, now: noon))
        try await agenda.started(run: run.id, task: "t_live")
        #expect(try await agenda.recover(now: noon, isLive: { $0 == "t_live" }).isEmpty)
        #expect(try await agenda.runs(of: item.id, limit: 1).first?.state == .running)
    }

    @Test func activeHoursMoveASlotToTheNextStartOfTheWindow() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let hours = ActiveHours(startMinute: 9 * 60, endMinute: 17 * 60)
        let late = try Date("2026-12-04T18:00:00Z", strategy: .iso8601)
        let item = try await agenda.add(watch(hours: hours), now: late)
        #expect(item.nextAt == (try Date("2026-12-05T09:00:00Z", strategy: .iso8601)), "19:00 is outside 09:00 to 17:00, so it waits for the morning")
        #expect(hours.contains(minute: 9 * 60) && !hours.contains(minute: 17 * 60))
        let overnight = ActiveHours(startMinute: 22 * 60, endMinute: 6 * 60)
        #expect(overnight.contains(minute: 23 * 60) && overnight.contains(minute: 60) && !overnight.contains(minute: 12 * 60))
    }

    @Test func bookkeepingNeverMovesTheEditTimeSoSyncKeepsThePersonsChange() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let item = try await agenda.add(watch(), now: noon)
        let slot = try #require(item.nextAt)
        let run = try #require(try await agenda.claim(item.id, slot: slot, attempt: 0, now: slot))
        try await agenda.finish(run: run.id, state: .finished, outcome: .progress, note: "Down to 412", costUSD: 0.02, matter: "price-412", now: slot)
        let after = try #require(try await agenda.item(item.id))
        #expect(after.updatedAt == item.updatedAt)
        #expect(after.outcome == .progress && after.outcomeNote == "Down to 412" && after.matter == "price-412" && abs(after.costUSD - 0.02) < 1e-9)
        let next = try #require(after.nextAt)
        let quiet = try #require(try await agenda.claim(item.id, slot: next, attempt: 0, now: slot.addingTimeInterval(3600)))
        try await agenda.finish(run: quiet.id, state: .quiet, outcome: .noChange, note: "Nothing changed.", costUSD: 0, matter: nil, now: slot.addingTimeInterval(3600))
        #expect(try await agenda.item(item.id)?.matter == "price-412", "a run with no news keeps the last matter")
    }

    @Test func watchesAreCappedAndCheckOftenAtMostEveryFifteenMinutes() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        await #expect(throws: AgendaError.self) { _ = try await agenda.add(watch(every: 600), now: noon) }
        for index in 0..<AgendaStore.maxWatches { _ = try await agenda.add(watch("w\(index)"), now: noon) }
        await #expect(throws: AgendaError.self) { _ = try await agenda.add(watch("one more"), now: noon) }
    }

    @Test func aRemindersSurfacingWaitsForThePersonAndARepeatMovesOn() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let once = try await agenda.add(AgendaDraft(kind: .reminder, title: "Call", cadence: .once(noon.addingTimeInterval(60))), now: noon)
        let daily = try await agenda.add(AgendaDraft(kind: .reminder, title: "Stretch", cadence: .daily(hour: 12, minute: 30, weekdays: []), zone: "UTC"), now: noon)
        let later = noon.addingTimeInterval(3600)
        #expect(try await agenda.due(at: later, limit: 10).map(\.id) == [once.id, daily.id])
        for item in [once, daily] { try await agenda.markNotified(item.id, at: later) }
        #expect(try await agenda.due(at: later, limit: 10).isEmpty)
        let surfaced = try #require(try await agenda.item(once.id))
        #expect(surfaced.isDue(at: later) && surfaced.nextAt == nil)
        #expect(try await agenda.item(daily.id)?.nextAt == noon.addingTimeInterval(86_400 + 1800))
    }

    @Test func aNewTimeZoneMovesOnlyDailyTimesThatFollowTheSystemZone() async throws {
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer)
        let follows = try await agenda.add(AgendaDraft(kind: .reminder, title: "Stretch", cadence: .daily(hour: 9, minute: 0, weekdays: [])), now: noon)
        let pinned = try await agenda.add(AgendaDraft(kind: .reminder, title: "Standup", cadence: .daily(hour: 9, minute: 0, weekdays: []), zone: "Asia/Tokyo"), now: noon)
        let once = try await agenda.add(AgendaDraft(kind: .reminder, title: "Call", cadence: .once(noon.addingTimeInterval(7_200))), now: noon)
        // Times worked out in a zone three hours away, as the system zone was before it changed.
        let shifted = [follows, pinned, once].map { ($0.id, $0.nextAt!.addingTimeInterval(3 * 3_600)) }
        try await database.writer.write { db in for (id, at) in shifted { try db.execute(sql: "UPDATE agenda SET next_at = ? WHERE id = ?", arguments: [at, id]) } }
        #expect(try await agenda.rezone(now: noon) == 1)
        #expect(try await agenda.item(follows.id)?.nextAt == Cadence.daily(hour: 9, minute: 0, weekdays: []).next(after: noon, in: .autoupdatingCurrent))
        #expect(try await agenda.item(pinned.id)?.nextAt == shifted[1].1, "a zone of its own keeps its instant")
        #expect(try await agenda.item(once.id)?.nextAt == shifted[2].1, "a one-off time keeps its instant")
        #expect(try await agenda.rezone(now: noon) == 0, "a second pass finds nothing to move")
    }
}
