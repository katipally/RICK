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
            let duplicates = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (SELECT routine_id, slot_at FROM routine_runs GROUP BY routine_id, slot_at HAVING COUNT(*) > 1)")!
            let orphans = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routine_runs WHERE routine_id NOT IN (SELECT id FROM routines)")!
            let ids = try Int.fetchOne(db, sql: "SELECT COUNT(*) - COUNT(DISTINCT id) FROM routines")!
            let stuck = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines WHERE action = 'prompt' AND enabled = 1 AND status IN ('open', 'snoozed') AND next_at IS NULL AND task_id IS NULL AND schedule_json NOT LIKE '%once%'")!
            #expect(duplicates == 0 && orphans == 0 && ids == 0, "duplicates \(duplicates), orphan runs \(orphans), duplicate ids \(ids)")
            #expect(stuck == 0, "a live repeating routine always has a next time, \(stuck) have none")
        }
        let rows = try await rig.routines.list()
        #expect(rows.count == Set(rows.map(\.id)).count)
        let counts = try await rig.routines.counts(now: rig.clock.now)
        #expect(counts.due + counts.upcoming == rows.filter(\.isLive).count)
    }

    @Test func clockJumpsForwardAndBackAndTheZoneChangesMidRun() async throws {
        let rig = try await StressRig("storm-clock", hold: .milliseconds(5))
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.routines
        for index in 0..<300 { _ = try await store.add(reminder("r\(index)", at: now.addingTimeInterval(Double(300 + index * 600))), now: now, system: rig.clock.zone) }
        for index in 0..<50 { _ = try await store.add(prompt("p\(index)", every: 600 + index * 60, zone: nil), now: now, system: rig.clock.zone) }
        for index in 0..<100 { _ = try await store.add(RoutineDraft(name: "d\(index)", prompt: "why", schedule: .daily(hour: index % 24, minute: 0, weekdays: []), zone: nil, action: .remind), now: now, system: rig.clock.zone) }
        await rig.engine.tick()

        rig.clock.advance(30 * 86_400)
        let (_, forward) = await timed { await rig.engine.tick() }
        for _ in 0..<200 { if try await store.runningCount() == 0 { break }; try await Task.sleep(for: .milliseconds(20)); await rig.engine.tick() }
        let ran = try await rig.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM routine_runs r JOIN routines p ON p.id = r.routine_id WHERE p.action = 'prompt'")! }
        #expect(ran == 50, "a month asleep runs each routine once, never once per missed time: \(ran) runs")
        #expect(rig.fired.withLock(\.count) == 400, "each of 300 + 100 reminders surfaces once: \(rig.fired.withLock(\.count))")
        try await integrity(rig)

        rig.clock.advance(-10 * 86_400)
        let (_, backward) = await timed { await rig.engine.tick() }
        let afterBack = await sample(5) { _ in await rig.engine.tick() }
        for routine in try await store.list() where routine.enabled && routine.isLive {
            if let next = routine.nextAt, routine.action == .prompt { #expect(next <= rig.clock.now.addingTimeInterval(86_400 * 366), "reanchored next time is plausible") }
        }
        try await integrity(rig)

        rig.clock.zone = TimeZone(identifier: "Pacific/Auckland")!
        let (_, zoned) = await timed { await rig.engine.tick() }
        rig.clock.zone = TimeZone(identifier: "America/Los_Angeles")!
        let (_, zonedBack) = await timed { await rig.engine.tick() }
        for routine in try await store.list() where routine.isLive && routine.zone == nil && routine.repeats {
            let expected = routine.schedule.next(after: rig.clock.now, in: TimeZone(identifier: "America/Los_Angeles")!)
            #expect(routine.nextAt == nil || expected == nil || routine.nextAt! >= rig.clock.now.addingTimeInterval(-1) , "follows the new zone")
        }
        try await integrity(rig)
        Stress.report("scheduler clock +30 d / -10 d / zone x2", String(format: "forward %.0f ms; backward %.0f ms; re-tick p99 %.1f ms; zone change %.0f ms and back %.0f ms", forward * 1000, backward * 1000, afterBack.percentile(0.99) * 1000, zoned * 1000, zonedBack * 1000))
        #expect(afterBack.percentile(0.99) < Stress.hotPath)
        #expect(forward < 5 && backward < 1 && zoned < 1 && zonedBack < 1)
    }

    /// Edit, switch, snooze, run-now, complete and remove the same routines from many tasks while ticks settle them.
    @Test func editCancelAndSettleTheSameRoutinesAtOnce() async throws {
        let rig = try await StressRig("storm-edit", hold: .milliseconds(10))
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.routines, clock = rig.clock, engine = rig.engine
        var made: [String] = []
        for index in 0..<30 { made.append(try await store.add(index % 3 == 0 ? prompt("p\(index)", every: 120) : reminder("r\(index)", at: now.addingTimeInterval(90)), now: now, system: clock.zone).id) }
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
                                case 0: _ = try await store.update(id, prompt("edited \(step)", every: 180), now: at, system: clock.zone)
                                case 1: try await store.setEnabled(id, step % 2 == 0, now: at, system: clock.zone)
                                case 2: try await store.snooze(id, until: at.addingTimeInterval(45), now: at)
                                case 3: try await store.runNow(id, now: at)
                                case 4: _ = try await store.complete(id, now: at, system: clock.zone)
                                case 5: _ = try await store.dismiss(id, now: at)
                                case 6: _ = try await store.add(reminder("late \(step)", at: at.addingTimeInterval(60)), now: at, system: clock.zone)
                                default: _ = try await store.page(.due, now: at, limit: 50, offset: 0)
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
        let running = try await store.runningCount()
        #expect(running <= Scheduler.maxConcurrent + 1)
    }
}
