import Foundation
import GRDB
import RStore
import Testing
@testable import REngine

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct ScaleAgendaTests {
    /// The most live items Rick keeps (every watch it allows, the rest reminders), 500 ended, 50 runs on every live one.
    @Test func everyLiveItemFiveHundredEndedFiftyRunsEach() async throws {
        let rig = try await StressRig("scale-agenda")
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.agenda, every = Set(AgendaKind.allCases)
        var adds = Latencies()
        for index in 0..<500 {
            let id = try await store.add(reminder("ended \(index)", at: now.addingTimeInterval(86_400)), now: now).id
            _ = try await store.setStatus(id, .dismissed, now: now)
        }
        for index in 0..<AgendaStore.maxWatches { adds.add(try await timed { _ = try await store.add(watch("watch \(index)", every: 3600 + index * 60), now: now) }.seconds) }
        for index in 0..<(AgendaStore.maxActive - AgendaStore.maxWatches) {
            let draft = index % 4 == 0
                ? AgendaDraft(kind: .reminder, title: "daily \(index)", note: "why", cadence: .daily(hour: index % 24, minute: index % 60, weekdays: []))
                : reminder("reminder \(index)", at: now.addingTimeInterval(Double(3600 + index * 60)))
            adds.add(try await timed { _ = try await store.add(draft, now: now) }.seconds)
        }
        Stress.report("agenda seed", "add at scale: " + adds.summary)
        #expect(adds.percentile(0.99) < Stress.hotPath)
        await #expect(throws: (any Error).self) { _ = try await store.add(reminder("one too many", at: now.addingTimeInterval(9_999_999)), now: now) }

        try await rig.database.writer.write { db in
            try db.execute(sql: """
                WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 49)
                INSERT INTO agenda_runs (item_id, slot_at, started_at, state)
                SELECT a.id, datetime(?, '-' || (n.i + 1) || ' hours'), ?, 'finished' FROM agenda a, n WHERE a.status IN ('open', 'snoozed')
                """, arguments: [now, now])
        }
        let (live, ended, runRows) = try await rig.database.reader.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda WHERE status IN ('open', 'snoozed')")!, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda WHERE status IN ('done', 'dismissed')")!,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda_runs")!)
        }
        #expect(live == AgendaStore.maxActive && ended == 500, "live \(live), ended \(ended)")
        #expect(runRows == AgendaStore.maxActive * 50)

        let tick = await sample(50) { _ in await rig.engine.tick() }
        Stress.report("agenda tick idle", tick.summary)
        let next = try await sample(200) { _ in _ = try await store.nextDue(after: now) }
        let due = try await sample(100) { _ in _ = try await store.due(at: now.addingTimeInterval(7200), limit: 50) }
        let watches = try await sample(100) { _ in _ = try await store.list([.watch]) }
        let all = try await sample(10) { _ in _ = try await store.list(every) }
        let withEnded = try await sample(10) { _ in _ = try await store.list(every, includeEnded: true) }
        let history = try await sample(100) { _ in _ = try await store.runs(of: try #require(try await store.list([.watch]).first).id, limit: AgendaStore.keptRuns) }
        Stress.report("agenda read", "nextDue \(next.summary); due \(due.summary); list(watches) \(watches.summary); list(all) \(all.summary); list(ended too) \(withEnded.summary); runs(of) \(history.summary)")
        for latencies in [tick, next, due, watches, history] { #expect(latencies.percentile(0.99) < Stress.hotPath, "\(latencies.summary)") }
        #expect(all.worst < 0.5 && withEnded.worst < 0.5, "list of everything: \(all.summary); with ended: \(withEnded.summary)")

        var edits = Latencies()
        let soonest = try await store.list([.reminder])
        for (index, item) in soonest.prefix(100).enumerated() {
            edits.add(try await timed { _ = try await store.edit(item.id, title: "edited", note: nil, cadence: .once(now.addingTimeInterval(7200)), activeHours: nil, now: now) }.seconds)
            edits.add(try await timed { _ = try await store.remove(soonest[soonest.count - 1 - index].id) }.seconds)
        }
        Stress.report("agenda edit", "edit/remove at scale: " + edits.summary)
        #expect(edits.percentile(0.99) < Stress.hotPath)
        let ids = try await store.list(every, includeEnded: true).map(\.id)
        #expect(Set(ids).count == ids.count, "no duplicate agenda ids")
    }

    /// 500 reminders and every allowed watch due on one tick, with the scheduler's concurrency cap.
    @Test func fiveHundredDueAtOnce() async throws {
        let rig = try await StressRig("scale-fire", hold: .milliseconds(20))
        defer { Task { await rig.cleanUp() } }
        let now = rig.clock.now, store = rig.agenda
        for index in 0..<500 { _ = try await store.add(reminder("r\(index)", at: now.addingTimeInterval(Double(60 + index))), now: now) }
        for index in 0..<AgendaStore.maxWatches { _ = try await store.add(watch("w\(index)", every: 3600), now: now) }
        rig.clock.advance(3700)
        let (_, seconds) = await timed { await rig.engine.tick() }
        let surfaced = try await rig.surfaced()
        Stress.report("scheduler 500 reminders + \(AgendaStore.maxWatches) watches due", String(format: "first tick %.0f ms, %d surfaced", seconds * 1000, surfaced))
        #expect(surfaced == 500, "each reminder surfaces once")
        #expect(try await rig.runningRuns() <= Scheduler.maxConcurrent + 1, "concurrency cap held")
        for _ in 0..<400 {
            await rig.engine.tick()
            if try await rig.runningRuns() == 0, rig.started.withLock({ $0 }) >= AgendaStore.maxWatches { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rig.started.withLock { $0 } == AgendaStore.maxWatches, "each watch runs exactly once for the slot, started \(rig.started.withLock { $0 })")
        let again = await sample(5) { _ in await rig.engine.tick() }
        #expect(try await rig.surfaced() == 500, "a settled slot never fires twice")
        Stress.report("scheduler re-tick after settle", again.summary)
        let slots = try await rig.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM (SELECT item_id, slot_at FROM agenda_runs WHERE state = 'finished' GROUP BY item_id, slot_at HAVING COUNT(*) > 1)")! }
        #expect(slots == 0)
    }
}
