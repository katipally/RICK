import Foundation
import GRDB
import RSync
import RStore
import Testing
@testable import RPhone

struct WorkPruningTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    private func task(_ id: String, state: String, updated: Date, steps: Int = 0, in db: Database) throws {
        try db.execute(sql: "INSERT INTO mac_task (id, origin, goal, state, created_at, updated_at) VALUES (?, 'phone', 'g', ?, ?, ?)", arguments: [id, state, updated, updated])
        for n in 1...max(steps, 1) where steps > 0 {
            try db.execute(sql: "INSERT INTO mac_step (task_id, n, kind, title, status, at) VALUES (?, ?, 'tool', 't', 'ok', ?)", arguments: [id, n, updated])
        }
    }

    private func count(_ table: String, _ database: RickDatabase) async throws -> Int {
        try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 }
    }

    @Test func stepsOfFinishedTasksGoAfterTwoWeeksAndTheTaskStaysUntilThirtyDays() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        try await database.writer.write { db in
            try task("recent", state: "done", updated: ago(13), steps: 2, in: db)
            try task("stepsGo", state: "failed", updated: ago(20), steps: 3, in: db)
            try task("taskGoes", state: "cancelled", updated: ago(31), steps: 1, in: db)
            try task("running", state: "running", updated: ago(90), steps: 2, in: db)
        }
        await WorkPruning.run(database: database, sync: sync, now: now)
        let steps = try await database.reader.read { try Row.fetchAll($0, sql: "SELECT task_id, COUNT(*) AS n FROM mac_step GROUP BY task_id ORDER BY task_id").map { ($0["task_id"] as String, $0["n"] as Int) } }
        #expect(steps.map(\.0) == ["recent", "running"] && steps.map(\.1) == [2, 2])
        let tasks = try await database.reader.read { try String.fetchAll($0, sql: "SELECT id FROM mac_task ORDER BY id") }
        #expect(tasks == ["recent", "running", "stepsGo"])
        let keys = Set(sync.enqueuedKeys)
        #expect(keys.contains(SyncKey(.macTask, SyncName.task("taskGoes"))) && keys.contains(SyncKey(.macStep, SyncName.step(task: "stepsGo", n: 2))))
        #expect(!keys.contains(SyncKey(.macTask, SyncName.task("running"))), "a task that is still going is never pruned")
    }

    @Test func eachPassDeletesAtMostTwoHundredTasksSoABacklogIsWorkedOffOverRuns() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        try await database.writer.write { db in for index in 0..<250 { try task("old-\(index)", state: "done", updated: ago(40), in: db) } }
        await WorkPruning.run(database: database, sync: sync, now: now)
        #expect(try await count("mac_task", database) == 50)
        await WorkPruning.run(database: database, sync: sync, now: now)
        #expect(try await count("mac_task", database) == 0)
    }

    @Test func oldPromptsStalePresenceAndOldNoticeDraftsGoAndFreshOnesStay() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let stale = WorkNotice(kind: .finished, title: "old", createdAt: ago(3)), fresh = WorkNotice(kind: .finished, title: "new", createdAt: ago(1))
        let (staleKey, freshKey): (SyncKey, SyncKey) = try await database.writer.write { db in
            for (id, expires) in [("oldPrompt", ago(31)), ("newPrompt", ago(1))] {
                try db.execute(sql: "INSERT INTO approval_prompt (id, tool, action, summary, truncated, risk, device, device_name, expires_at, created_at, state) VALUES (?, 't', 'a', 's', 0, 'read', 'd', 'D', ?, ?, 'expired')", arguments: [id, expires, expires])
            }
            for (device, beat) in [("oldPhone", ago(91)), ("newPhone", ago(2))] {
                try db.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at) VALUES (?, 'n', 'ios', 'online', ?)", arguments: [device, beat])
            }
            return (try stale.stage(in: db), try fresh.stage(in: db))
        }
        await WorkPruning.run(database: database, sync: sync, now: now)
        #expect(try await database.reader.read { try String.fetchAll($0, sql: "SELECT id FROM approval_prompt") } == ["newPrompt"])
        #expect(try await database.reader.read { try String.fetchAll($0, sql: "SELECT device FROM presence") } == ["newPhone"])
        let drafts = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_state WHERE key LIKE 'notice.%'") }
        #expect(drafts == 1)
        let keys = Set(sync.enqueuedKeys)
        #expect(keys.contains(staleKey) && !keys.contains(freshKey))
    }

    @Test func aFinishedTaskTakesItsRelayCursorWithIt() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO mac_task (id, origin, goal, state, engine_task, created_at, updated_at) VALUES ('t1', 'phone', 'g', 'done', 'engine-1', ?, ?)", arguments: [ago(40), ago(40)])
            try db.execute(sql: "INSERT INTO sync_state (key, value) VALUES ('relay.cursor.engine-1', ?)", arguments: [Data("5".utf8)])
        }
        await WorkPruning.run(database: database, sync: sync, now: now)
        #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_state WHERE key = 'relay.cursor.engine-1'") } == 0)
    }
}
