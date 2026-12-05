import Foundation
import GRDB
import os
import RChat
import RStore
import Testing
@testable import REngine

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct SchedulerStormTests {
    private func integrity(_ rig: StressRig) async throws {
        try await rig.database.writer.read { db in
            let duplicates = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (SELECT item_id, slot_at FROM agenda_runs WHERE state = 'finished' GROUP BY item_id, slot_at HAVING COUNT(*) > 1)")!
            let orphans = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda_runs WHERE item_id NOT IN (SELECT id FROM agenda)")!
            let ids = try Int.fetchOne(db, sql: "SELECT COUNT(*) - COUNT(DISTINCT id) FROM agenda")!
            let stuck = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda WHERE status IN ('open', 'snoozed') AND next_at IS NULL AND cadence_json NOT LIKE '%once%'")!
            #expect(duplicates == 0 && orphans == 0 && ids == 0, "duplicates \(duplicates), orphan runs \(orphans), duplicate ids \(ids)")
            #expect(stuck == 0, "a live repeating item always has a next time, \(stuck) have none")
        }
        let rows = try await rig.agenda.list(Set(AgendaKind.allCases), includeEnded: true)
        #expect(rows.count == Set(rows.map(\.id)).count)
    }

    @Test func clockJumpsForwardAndBackAndTheZoneChangesMidRun() async throws {
        let rig = try await StressRig("storm-clock", hold: .milliseconds(5))
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.agenda
        for index in 0..<300 { _ = try await store.add(reminder("r\(index)", at: now.addingTimeInterval(Double(300 + index * 600))), now: now) }
        for index in 0..<AgendaStore.maxWatches { _ = try await store.add(watch("w\(index)", every: Cadence.minimumWatchInterval + index * 60, zone: nil), now: now) }
        for index in 0..<100 { _ = try await store.add(AgendaDraft(kind: .reminder, title: "d\(index)", note: "why", cadence: .daily(hour: index % 24, minute: 0, weekdays: [])), now: now) }
        await rig.engine.tick()

        rig.clock.advance(30 * 86_400)
        let (_, forward) = await timed { await rig.engine.tick() }
        for _ in 0..<200 { if try await rig.runningRuns() == 0 { break }; try await Task.sleep(for: .milliseconds(20)); await rig.engine.tick() }
        let ran = try await rig.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM (SELECT DISTINCT r.item_id, r.slot_at FROM agenda_runs r JOIN agenda a ON a.id = r.item_id WHERE a.kind = 'watch')")! }
        #expect(ran == AgendaStore.maxWatches, "a month asleep runs each watch once, never once per missed time: \(ran) runs")
        let once = try await rig.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM agenda WHERE kind = 'reminder' AND cadence_json LIKE '%once%' AND status = 'open' AND next_at <= ?", arguments: [rig.clock.now])! }
        #expect(once == 0, "each one-off reminder has surfaced, \(once) still wait")
        try await integrity(rig)

        rig.clock.advance(-10 * 86_400)
        let (_, backward) = await timed { await rig.engine.tick() }
        let afterBack = await sample(5) { _ in await rig.engine.tick() }
        for item in try await store.list([.watch]) where item.isLive {
            if let next = item.nextAt { #expect(next <= rig.clock.now.addingTimeInterval(86_400 * 366), "reanchored next time is plausible") }
        }
        try await integrity(rig)

        rig.clock.zone = TimeZone(identifier: "Pacific/Auckland")!
        let (_, zoned) = await timed { await rig.engine.tick() }
        rig.clock.zone = TimeZone(identifier: "America/Los_Angeles")!
        let (_, zonedBack) = await timed { await rig.engine.tick() }
        for item in try await store.list(Set(AgendaKind.allCases)) where item.isLive && item.zone == nil && item.cadence.repeats {
            #expect(item.nextAt.map { $0 >= rig.clock.now.addingTimeInterval(-1) } ?? true, "follows the new zone")
        }
        try await integrity(rig)
        Stress.report("scheduler clock +30 d / -10 d / zone x2", String(format: "forward %.0f ms; backward %.0f ms; re-tick p99 %.1f ms; zone change %.0f ms and back %.0f ms", forward * 1000, backward * 1000, afterBack.percentile(0.99) * 1000, zoned * 1000, zonedBack * 1000))
        #expect(afterBack.percentile(0.99) < Stress.hotPath)
        #expect(forward < 5 && backward < 1 && zoned < 1 && zonedBack < 1)
    }

    /// Edit, pause, resume, snooze, complete and remove the same agenda items from many tasks while ticks settle them.
    @Test func editCancelAndSettleTheSameItemsAtOnce() async throws {
        let rig = try await StressRig("storm-edit", hold: .milliseconds(10))
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.agenda, clock = rig.clock, engine = rig.engine
        var made: [String] = []
        for index in 0..<30 { made.append(try await store.add(index % 3 == 0 ? watch("w\(index)", every: Cadence.minimumWatchInterval) : reminder("r\(index)", at: now.addingTimeInterval(90)), now: now).id) }
        let ids = made
        let errors = OSAllocatedUnfairLock(initialState: [String: Int]())
        @Sendable func tolerate(_ body: @Sendable () async throws -> Void) async { do { try await body() } catch { errors.withLock { $0[String(describing: type(of: error)), default: 0] += 1 } } }
        try await withDeadline(120) {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for _ in 0..<150 { clock.advance(30); await engine.tick(); try? await Task.sleep(for: .milliseconds(2)) } }
                for worker in 0..<8 {
                    group.addTask {
                        var generator = SystemRandomNumberGenerator()
                        for step in 0..<200 {
                            let id = ids.randomElement(using: &generator)!, at = clock.now
                            await tolerate {
                                switch (step + worker) % 8 {
                                case 0: _ = try await store.edit(id, title: "edited \(step)", note: nil, cadence: nil, activeHours: nil, now: at)
                                case 1: _ = try await store.setStatus(id, step % 2 == 0 ? .open : .paused, now: at)
                                case 2: _ = try await store.snooze(id, until: at.addingTimeInterval(45), now: at)
                                case 3: try await store.markNotified(id, at: at)
                                case 4: _ = try await store.complete(id, at: at)
                                case 5: _ = try await store.setStatus(id, .dismissed, now: at)
                                case 6: _ = try await store.add(reminder("late \(step)", at: at.addingTimeInterval(60)), now: at)
                                default: _ = try await store.due(at: at, limit: 50)
                                }
                            }
                        }
                    }
                }
            }
        }
        Stress.report("scheduler tick x150 vs 8 workers x 200 edit/cancel ops", "tolerated errors \(errors.withLock { $0 })")
        try await Task.sleep(for: .milliseconds(200))
        try await integrity(rig)
        #expect(try await rig.runningRuns() <= Scheduler.maxConcurrent + 1)
    }
}
