import Foundation
import GRDB
import RStore
import Testing
@testable import REngine

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct ScaleRoutineTests {
    /// 2000 live (1900 reminders, 100 prompt routines), 500 ended, 50 runs on every live one.
    @Test func twoThousandLiveFiveHundredEndedFiftyRunsEach() async throws {
        let rig = try await StressRig("scale-routines")
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.routines
        var adds = Latencies()
        for index in 0..<500 {
            let id = try await store.add(reminder("ended \(index)", at: now.addingTimeInterval(86_400)), now: now, system: rig.clock.zone).id
            try await store.dismiss(id, now: now)
        }
        for index in 0..<100 { adds.add(try await timed { _ = try await store.add(prompt("routine \(index)", every: 3600 + index * 60), now: now, system: rig.clock.zone) }.seconds) }
        for index in 0..<1900 {
            let draft = index % 4 == 0
                ? RoutineDraft(name: "daily \(index)", prompt: "why", schedule: .daily(hour: index % 24, minute: index % 60, weekdays: []), zone: nil, action: .remind)
                : reminder("reminder \(index)", at: now.addingTimeInterval(Double(3600 + index * 60)))
            adds.add(try await timed { _ = try await store.add(draft, now: now, system: rig.clock.zone) }.seconds)
        }
        Stress.report("routines seed", "add at scale: " + adds.summary)
        #expect(adds.percentile(0.99) < Stress.hotPath)
        await #expect(throws: (any Error).self) { _ = try await store.add(reminder("one too many", at: now.addingTimeInterval(9_999_999)), now: now, system: rig.clock.zone) }

        try await rig.database.writer.write { db in
            try db.execute(sql: """
                WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 49)
                INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note)
                SELECT r.id, datetime(?, '-' || (n.i + 1) || ' hours'), ?, 'ran', '' FROM routines r, n WHERE r.status IN ('open', 'snoozed')
                """, arguments: [now, now])
        }
        let counts = try await store.counts(now: now)
        #expect(counts.due + counts.upcoming == 2000 && counts.finished == 500, "\(counts)")
        let runRows = try await rig.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM routine_runs")! }
        #expect(runRows == 100_000)

        let tick = await sample(50) { _ in await rig.engine.tick() }
        Stress.report("routines tick idle", tick.summary)
        let next = try await sample(200) { _ in _ = try await store.nextDue() }
        let counting = try await sample(100) { _ in _ = try await store.counts(now: now) }
        var pages = Latencies()
        for scope in [RoutineStore.Scope.due, .upcoming, .finished] {
            for offset in stride(from: 0, to: 600, by: 50) { pages.add(try await timed { _ = try await store.page(scope, now: now, limit: 50, offset: offset) }.seconds) }
        }
        let soon = try await sample(100) { _ in _ = try await store.soonest(limit: 20) }
        let all = try await sample(10) { _ in _ = try await store.list() }
        let prompts = try await sample(20) { _ in _ = try await store.list(promptsOnly: true) }
        let history = try await sample(100) { _ in _ = try await store.runs(of: try #require(try await store.soonest(limit: 1).first).id) }
        Stress.report("routines read", "nextDue \(next.summary); counts \(counting.summary); page \(pages.summary); soonest \(soon.summary); list(all) \(all.summary); list(prompts) \(prompts.summary); runs(of) \(history.summary)")
        for latencies in [tick, next, counting, pages, soon, prompts] { #expect(latencies.percentile(0.99) < Stress.hotPath, "\(latencies.summary)") }
        #expect(all.worst < 0.5, "list of everything: \(all.summary)")

        var edits = Latencies()
        let live = try await store.soonest(limit: 200)
        for routine in live.prefix(100) {
            edits.add(try await timed { _ = try await store.update(routine.id, reminder("edited", at: now.addingTimeInterval(7200)), now: now, system: rig.clock.zone) }.seconds)
            edits.add(try await timed { try await store.remove(live[live.count - 1 - edits.samples.count / 2].id) }.seconds)
        }
        Stress.report("routines edit", "update/remove at scale: " + edits.summary)
        #expect(edits.percentile(0.99) < Stress.hotPath)
        let ids = try await store.list().map(\.id)
        #expect(Set(ids).count == ids.count, "no duplicate routine ids")
    }

    /// 500 reminders and 100 prompt routines due on one tick, with the engine's concurrency cap.
    @Test func fiveHundredDueAtOnce() async throws {
        let rig = try await StressRig("scale-fire", hold: .milliseconds(20))
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.routines
        for index in 0..<500 { _ = try await store.add(reminder("r\(index)", at: now.addingTimeInterval(Double(60 + index))), now: now, system: rig.clock.zone) }
        for index in 0..<100 { _ = try await store.add(prompt("p\(index)", every: 3600), now: now, system: rig.clock.zone) }
        rig.clock.advance(3700)
        let (_, seconds) = await timed { await rig.engine.tick() }
        Stress.report("scheduler 500 reminders + 100 prompts due", String(format: "first tick %.0f ms, %d surfaced", seconds * 1000, rig.fired.withLock(\.count)))
        #expect(rig.fired.withLock(\.count) == 500)
        #expect(Set(rig.fired.withLock { $0.map(\.id) }).count == 500, "each reminder surfaces once")
        let running = try await store.runningCount()
        #expect(running <= Scheduler.maxConcurrent + 1, "concurrency cap held, running \(running)")
        for _ in 0..<400 {
            await rig.engine.tick()
            if try await store.runningCount() == 0, rig.started.withLock({ $0 }) >= 100 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rig.started.withLock { $0 } == 100, "each routine runs exactly once for the slot, started \(rig.started.withLock { $0 })")
        let again = await sample(5) { _ in await rig.engine.tick() }
        #expect(rig.fired.withLock(\.count) == 500, "a settled slot never fires twice")
        Stress.report("scheduler re-tick after settle", again.summary)
        let slots = try await rig.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM (SELECT routine_id, slot_at FROM routine_runs GROUP BY routine_id, slot_at HAVING COUNT(*) > 1)")! }
        #expect(slots == 0)
    }
}
