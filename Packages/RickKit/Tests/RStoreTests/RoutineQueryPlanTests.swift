import Foundation
import GRDB
import Testing
@testable import RStore

private let noon = try! Date("2026-11-02T12:00:00Z", strategy: .iso8601)

private func seeded(live: Int = 2_000, ended: Int = 400) async throws -> (RickDatabase, RoutineStore) {
    let database = try RickDatabase.inMemory()
    try await database.writer.write { db in
        for index in 0..<live {
            let remind = index % 4 == 0
            try db.execute(sql: """
                INSERT INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, enabled, next_at, created_at, updated_at, action, status, notified_at)
                VALUES (?, ?, '', '{"once":{"_0":"2026-11-03T00:00:00Z"}}', 'UTC', NULL, 'run', ?, ?, ?, ?, ?, 'open', ?)
                """, arguments: ["r_\(index)", "n\(index)", index % 9 != 0, noon.addingTimeInterval(Double(index - 1_000) * 60), noon, noon, remind ? "remind" : "prompt", index % 40 == 0 ? noon : nil])
        }
        for index in 0..<ended {
            try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at, action, status, completed_at) VALUES (?, 'e', '', '{}', 'run', 1, ?, ?, 'prompt', 'done', ?)",
                           arguments: ["e_\(index)", noon, noon, noon.addingTimeInterval(Double(index))])
        }
    }
    return (database, RoutineStore(database: database))
}

/// Every statement the store runs on the writer's connection while `work` runs, with its query plan.
private func plans(_ database: RickDatabase, _ work: () async throws -> Void) async throws -> [(sql: String, plan: [String])] {
    let log = Locked<[String]>([])
    try await database.writer.write { db in db.trace(options: .statement) { if case .statement(let statement) = $0 { log.withLock { $0.append(statement.expandedSQL) } } } }
    try await work()
    return try await database.writer.write { db in
        db.trace(options: [])
        return try log.value.filter { $0.hasPrefix("SELECT") }.map { sql in (sql, try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql).map { $0["detail"] as String }) }
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func withLock(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private func scans(_ found: [(sql: String, plan: [String])]) -> [String] {
    found.flatMap { item in item.plan.filter { ($0.hasPrefix("SCAN") && !$0.contains("USING") && !$0.contains("CONSTANT ROW")) }.map { "\($0) in \(item.sql.prefix(160))" } }
}

@Test func theSchedulerTickAndTheListsReadThroughIndexesNotTableScans() async throws {
    let (database, store) = try await seeded()
    let found = try await plans(database) {
        _ = try await store.due(now: noon)
        _ = try await store.dueReminders(now: noon)
        _ = try await store.nextDue()
        _ = try await store.page(.due, now: noon)
        _ = try await store.page(.upcoming, now: noon)
        _ = try await store.page(.finished, now: noon)
        _ = try await store.counts(now: noon)
        _ = try await store.soonest(limit: 5)
        _ = try await store.runs(of: "r_1")
        _ = try await store.nextWake(after: noon)
        _ = try await store.unreadCount()
        try await store.rezone(now: noon, system: TimeZone(identifier: "UTC")!)
    }
    #expect(scans(found) == [])
}


@Test func theNextTimeOrderComesFromTheIndexNotASort() async throws {
    let (database, store) = try await seeded()
    let found = try await plans(database) {
        _ = try await store.soonest(limit: 50)
        _ = try await store.page(.upcoming, now: noon, limit: 50, offset: 100)
    }
    #expect(!found.isEmpty && found.allSatisfy { !$0.plan.contains { $0.contains("TEMP B-TREE") } }, "\(found.map(\.plan))")
}

@Test func soonestAndUpcomingKeepTheirOrderAcrossTheTimedAndUnscheduledSplit() async throws {
    let (_, store) = try await seeded(live: 40, ended: 0)
    let timed = try await store.soonest(limit: 1_000)
    let all = timed.map(\.id)
    #expect(all.count == 40)
    #expect(timed.drop { $0.nextAt != nil }.allSatisfy { $0.nextAt == nil }, "routines with no next time come last")
    #expect(zip(timed, timed.dropFirst()).allSatisfy { $0.nextAt == nil || $1.nextAt == nil || $0.nextAt! <= $1.nextAt! })
    #expect(try await store.soonest(limit: 7).map(\.id) == Array(all.prefix(7)))
    var paged: [String] = []
    for offset in stride(from: 0, to: 60, by: 7) { paged += try await store.page(.upcoming, now: noon, limit: 7, offset: offset).map(\.id) }
    let upcoming = try await store.page(.upcoming, now: noon, limit: 1_000).map(\.id)
    let due = try await store.page(.due, now: noon, limit: 1_000).map(\.id)
    #expect(paged == upcoming && Set(upcoming).isDisjoint(with: due))
    #expect(try await store.counts(now: noon).due == due.count && due.count + upcoming.count == 40)
}

@Test func aRowWhoseScheduleIsNotJSONCannotStopTheTickOrTheMigration() async throws {
    let (database, store) = try await seeded(live: 3, ended: 0)
    try await database.writer.write { db in try db.execute(sql: "UPDATE routines SET schedule_json = 'garbage', zone = NULL, computed_zone = 'Asia/Tokyo' WHERE id = 'r_1'") }
    let utc = TimeZone(identifier: "UTC")!
    try await store.rezone(now: noon, system: utc)
    try await store.reanchor(now: noon, system: utc)
    #expect(try await store.soonest(limit: 10).count == 2, "the unreadable row is skipped, not thrown")
}

@Test func aDueRowThatCannotBeReadIsDisabledOnceAndKeptForInspection() async throws {
    let (database, store) = try await seeded(live: 3, ended: 0)
    try await database.writer.write { db in try db.execute(sql: "UPDATE routines SET schedule_json = 'garbage' WHERE id = 'r_1'") }
    let enabled = { try await database.writer.read { db in try Bool.fetchOne(db, sql: "SELECT enabled FROM routines WHERE id = 'r_1'")! } }
    #expect(try await store.due(now: noon).map(\.id) == ["r_2"])
    #expect(try await !enabled(), "the scheduler stops seeing the row")
    #expect(try await database.writer.read { db in try String.fetchOne(db, sql: "SELECT schedule_json FROM routines WHERE id = 'r_1'") } == "garbage")
    #expect(try await store.due(now: noon).map(\.id) == ["r_2"])
}

@Test func aStaleFiringNeverOverwritesAnEditASnoozeOrARemoval() async throws {
    let store = RoutineStore(database: try .inMemory())
    let utc = TimeZone(identifier: "UTC")!
    func fire(_ routine: Routine) async throws -> Int64? { try await store.settle(routine.id, slot: routine.nextAt!, next: routine.nextAt!.addingTimeInterval(86_400), kind: .ran, note: "", now: noon) }
    let edited = try await store.add(RoutineDraft(name: "a", prompt: "p", schedule: .every(seconds: 60), zone: "UTC"), now: noon, system: utc)
    let moved = RoutineDraft(name: "a", prompt: "p", schedule: .daily(hour: 9, minute: 0, weekdays: []), zone: "UTC")
    let after = try await store.update(edited.id, moved, now: noon, system: utc).nextAt
    #expect(try await fire(edited) == nil)
    #expect(try await store.routine(edited.id)?.nextAt == after, "the edit's next time survives a firing read before it")
    let off = try await store.add(RoutineDraft(name: "b", prompt: "p", schedule: .every(seconds: 60), zone: "UTC"), now: noon, system: utc)
    try await store.setEnabled(off.id, false, now: noon, system: utc)
    #expect(try await store.settle(off.id, slot: off.nextAt!, next: nil, kind: .ran, note: "", now: noon) == nil)
    #expect(try await store.runs(of: off.id).isEmpty)
    let gone = try await store.add(RoutineDraft(name: "c", prompt: "p", schedule: .every(seconds: 60), zone: "UTC"), now: noon, system: utc)
    try await store.remove(gone.id)
    #expect(try await store.settle(gone.id, slot: gone.nextAt!, next: nil, kind: .ran, note: "", now: noon) == nil)
}

@Test func aClockSetBackToAClaimedSlotRunsNothingAndMovesOn() async throws {
    let store = RoutineStore(database: try .inMemory())
    let utc = TimeZone(identifier: "UTC")!
    let routine = try await store.add(RoutineDraft(name: "a", prompt: "p", schedule: .daily(hour: 12, minute: 30, weekdays: []), zone: "UTC"), now: noon, system: utc)
    let slot = routine.nextAt!, next = slot.addingTimeInterval(86_400)
    #expect(try await store.settle(routine.id, slot: slot, next: next, kind: .ran, note: "", now: slot) != nil)
    try await store.reanchor(now: slot.addingTimeInterval(-3_600), system: utc)
    #expect(try await store.routine(routine.id)?.nextAt == slot)
    #expect(try await store.settle(routine.id, slot: slot, next: next, kind: .ran, note: "", now: slot) == nil)
    #expect(try await store.routine(routine.id)?.nextAt == next)
    #expect(try await store.runs(of: routine.id).count == 1)
}

@Test func aRoutineOrRunWithAnUnreadableDateIsSkippedInListsAndThrowsOnItsOwn() async throws {
    let (database, store) = try await seeded(live: 3, ended: 0)
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE routines SET created_at = 'garbage' WHERE id = 'r_1'")
        for (slot, id) in [(noon, "r_0"), (noon.addingTimeInterval(60), "r_0")] {
            try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES (?, ?, ?, 'ran', '')", arguments: [id, slot, slot])
        }
        try db.execute(sql: "UPDATE routine_runs SET started_at = 'garbage' WHERE slot_at = ?", arguments: [noon.addingTimeInterval(60)])
    }
    #expect(try await store.soonest(limit: 10).map(\.id) == ["r_2"], "r_0 is disabled, r_1 is unreadable")
    #expect(try await store.page(.upcoming, now: noon, limit: 10).map(\.id).contains("r_1") == false)
    await #expect(throws: (any Error).self) { try await store.routine("r_1") }
    #expect(try await store.runs(of: "r_0").count == 1)
}