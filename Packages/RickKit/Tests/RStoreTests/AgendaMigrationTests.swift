import Foundation
import GRDB
import Testing
@testable import RStore

private func routine(_ db: Database, _ id: String, schedule: String, action: String = "prompt", timer: Bool = false, status: String = "open", task: String? = nil, options: String = "{}", next: String? = "2027-01-04 09:00:00") throws {
    try db.execute(sql: """
        INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, created_at, updated_at, action, status, timer, task_id, options_json, next_at)
        VALUES (?, ?, 'Do it', ?, 'run', 1, '2026-11-01 08:00:00', '2026-11-01 08:00:00', ?, ?, ?, ?, ?, ?)
        """, arguments: [id, "Name " + id, schedule, action, status, timer, task, options, next])
}

struct AgendaMigrationTests {
    @Test func oldRoutineRowsBecomeAgendaKindsGoalsAreDroppedAndFileSchedulesWaitPaused() throws {
        let queue = try DatabaseQueue()
        try RickDatabase.migrator().migrate(queue, upTo: "goals_retired")
        let once = #"{"once":{"_0":"2027-01-04T09:00:00Z"}}"#
        try queue.write { db in
            try routine(db, "rem", schedule: once, action: "remind")
            try routine(db, "tim", schedule: once, action: "remind", timer: true)
            try routine(db, "fol", schedule: once, task: "t1")
            try routine(db, "pro", schedule: #"{"every":{"seconds":600}}"#)
            try routine(db, "day", schedule: #"{"daily":{"hour":8,"minute":15,"weekdays":[2,3]}}"#)
            try routine(db, "goal", schedule: #"{"every":{"seconds":3600}}"#, options: #"{"goalID":"g1"}"#)
            try routine(db, "cron", schedule: #"{"cron":{"_0":"30 7 * * 1-5"}}"#)
            try routine(db, "bad", schedule: "not json")
            try routine(db, "old", schedule: once, action: "remind", status: "dismissed")
            try db.execute(sql: "INSERT OR IGNORE INTO sync_record (record_type, record_name) VALUES ('Routine', 'rt-rem'), ('RoutineRun', 'run-x'), ('Segment', 'seg-s')")
        }
        try RickDatabase.migrator().migrate(queue)
        try queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, kind, status, note, cadence_json FROM agenda ORDER BY id")
            let kinds = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0["kind"] as String) })
            #expect(kinds == ["rem": "reminder", "tim": "timer", "fol": "followUp", "pro": "watch", "day": "watch", "cron": "watch"])
            let status = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0["status"] as String) })
            #expect(status["rem"] == "open" && status["fol"] == "open" && status["pro"] == "paused" && status["cron"] == "paused", "a routine that ran a prompt waits for the person to look it over")
            let cron = try #require(rows.first { $0["id"] == "cron" })
            #expect((cron["note"] as String).hasPrefix("Was a routine file schedule: 30 7 * * 1-5"))
            #expect(try AgendaStore.decoder.decode(Cadence.self, from: Data((cron["cadence_json"] as String).utf8)) == .daily(hour: 7, minute: 30, weekdays: []))
            let fast = try #require(rows.first { $0["id"] == "pro" })
            #expect(try AgendaStore.decoder.decode(Cadence.self, from: Data((fast["cadence_json"] as String).utf8)) == .every(seconds: Cadence.minimumWatchInterval))
            #expect(try !db.tableExists("routines") && !db.tableExists("routine_runs") && !db.tableExists("heartbeat_tasks"))
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE record_type IN ('Routine', 'RoutineRun')") == 0)
            #expect(try String.fetchAll(db, sql: "SELECT record_type FROM sync_record") == ["Segment"])
        }
    }

    @Test func anAgendaChangeQueuesItsSyncRecordButBookkeepingDoesNot() throws {
        let queue = try DatabaseQueue()
        try RickDatabase.migrator().migrate(queue)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO agenda (id, kind, title, note, cadence_json, status, created_at, updated_at) VALUES ('a_1', 'watch', 'Price', 'n', '{}', 'open', 0, 0)")
            try db.execute(sql: "DELETE FROM sync_outbox")
            try db.execute(sql: "UPDATE agenda SET check_state = 'abc' WHERE id = 'a_1'")
        }
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_outbox") } == 0, "a check fingerprint stays on this Mac")
        try queue.write { try $0.execute(sql: "UPDATE agenda SET title = 'Flight price' WHERE id = 'a_1'") }
        #expect(try queue.read { try String.fetchAll($0, sql: "SELECT record_name FROM sync_outbox") } == ["agenda-a_1"])
    }
}
