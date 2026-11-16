import Foundation
import GRDB
import os
import RChat
import RCore
import RHome
import RMeetings
import RStore
import Testing
@testable import REngine

private let noon = Date.now

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct ResilienceTests {
    @Test func corruptSettingsFileKeepsTheLastGoodValueAndIsNeverOverwritten() async throws {
        let home = try Stress.home("res-settings")
        defer { try? FileManager.default.removeItem(at: home.root) }
        let url = home.settings
        let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        file.start()
        try file.update { $0 = (try? SettingsSchema.byKey["day_start_hour"]!.write(.int(7), into: $0)) ?? $0 }
        let good = try Data(contentsOf: url), lastGood = file.value
        var expected = lastGood
        let garbage: [(String, Data)] = [
            ("garbage", Data("not json at all".utf8)), ("truncated", good.prefix(good.count / 2)), ("empty", Data()), ("nul bytes", Data(repeating: 0, count: 4096)),
            ("array", Data("[1,2,3]".utf8)), ("null", Data("null".utf8)), ("wrong types", Data("{\"day_start_hour\":\"seven\",\"fan_out_limit\":[1]}".utf8)),
            ("10 MB", Data(repeating: 0x20, count: 10 << 20) + Data("{}".utf8)), ("deep", Data((String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)).utf8)),
            ("invalid utf8", Data([0x7B, 0xFF, 0xFE, 0x7D])), ("huge number", Data("{\"day_start_hour\":1e999}".utf8)),
        ]
        var accepted: [String] = []
        for (label, bytes) in garbage {
            try bytes.write(to: url)
            let (_, seconds) = await timed { file.reload() }
            #expect(seconds < 2, "\(label) took \(seconds) s")
            if file.error == nil { accepted.append(label); expected = file.value }
            else {
                #expect(file.value == expected, "\(label): the last good value stays")
                #expect(throws: (any Error).self) { try file.update { _ in } }
                #expect(try Data(contentsOf: url) == bytes, "\(label): an invalid file is never overwritten")
            }
        }
        try good.write(to: url)
        file.reload()
        #expect(file.error == nil && file.value == lastGood)
        Stress.report("corrupt settings.json x\(garbage.count)", "no crash; decoded-with-defaults: \(accepted)")
        let fresh = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try Data("{broken".utf8).write(to: url)
        fresh.start()
        #expect(fresh.error != nil && fresh.value == RickSettings())
    }

    @Test func corruptRowsAreSkippedNotFatal() async throws {
        let home = try Stress.home("res-rows")
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.prepare()
        let database = try await RickDatabase.open(directory: home.data)
        let routines = RoutineStore(database: database), tasks = TaskStore(database: database), sessions = SessionManager(database: database)
        for index in 0..<5 { _ = try await routines.add(reminder("good \(index)", at: noon.addingTimeInterval(Double(60 + index))), now: noon, system: TimeZone(identifier: "UTC")!) }
        let segment = try await sessions.createSideChat(title: "Chat", brief: "hello there")
        _ = try await sessions.append(role: .assistant, content: [.text("good reply")], status: .complete, to: segment)
        let task = try await tasks.create(TaskRecord(origin: "cli", goal: "good"), events: [.taskCreated(goal: "good", origin: "cli"), .textDelta(text: "a")])
        try await database.writer.write { db in
            let id = try String.fetchOne(db, sql: "SELECT id FROM routines LIMIT 1")!
            try db.execute(sql: "UPDATE routines SET schedule_json = '{\"nope\":', next_at = 'banana', status = 'weird' WHERE id = ?", arguments: [id])
            try db.execute(sql: "INSERT INTO routines (id, name, prompt, schedule_json, missed, enabled, next_at, created_at, updated_at, action, status) VALUES ('r_bad2', 'x', 'y', 'zzz', 'run', 1, 0, 0, 0, 'prompt', 'open')")
            try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES ('r_bad2', 'x', 'y', 'martian', 'n')")
            try db.execute(sql: "UPDATE message SET content_json = '[{\"type\":\"image\"' WHERE role = 'assistant'")
            try db.execute(sql: "INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at, active) VALUES ('m_bad', ?, 99, 'assistant', 'complete', '{}', 'yesterday', 1)", arguments: [segment])
            try db.execute(sql: "UPDATE task_events SET event_json = '{\"not\":\"an event\"}' WHERE task_id = ? AND seq = (SELECT MAX(seq) FROM task_events WHERE task_id = ?)", arguments: [task.id, task.id])
            try db.execute(sql: "UPDATE tasks SET status = 'gone', verification_json = '{{' WHERE id = ?", arguments: [task.id])
        }
        let rig = try await StressRig("res-rows-engine")
        defer { Task { await rig.cleanUp() } }
        var failures: [String] = []
        func attempt(_ label: String, _ body: () async throws -> Void) async { do { try await body() } catch { failures.append("\(label): \(error.localizedDescription.prefix(120))") } }
        await attempt("tryawaitroutines.list") { _ = try await routines.list() }
        await attempt("tryawaitroutines.page") { _ = try await routines.page(.due, now: noon.addingTimeInterval(86_400), limit: 50, offset: 0) }
        await attempt("tryawaitroutines.page") { _ = try await routines.page(.upcoming, now: noon, limit: 50, offset: 0) }
        await attempt("tryawaitroutines.due") { _ = try await routines.due(now: noon.addingTimeInterval(86_400)) }
        await attempt("tryawaitroutines.dueReminders") { _ = try await routines.dueReminders(now: noon.addingTimeInterval(86_400)) }
        await attempt("tryawaitroutines.counts") { _ = try await routines.counts(now: noon) }
        await attempt("tryawaitroutines.runs") { _ = try await routines.runs(of: "r_bad2") }
        await attempt("tryawaitroutines.nextDue") { _ = try await routines.nextDue() }
        await attempt("tryawaitsessions.messages") { _ = try await sessions.messages(inSegment: segment) }
        await attempt("tryawaitsessions.page") { _ = try await sessions.page(inSegment: segment, before: nil, limit: 30) }
        await attempt("tryawaitsessions.resumeConversation") { _ = try await sessions.resumeConversation(segment) }
        await attempt("tryawaitsessions.search") { _ = try await sessions.search("good") }
        await attempt("tryawaitsessions.earlierMessages") { _ = try await sessions.earlierMessages(excluding: nil, before: nil, limit: 30) }
        await attempt("tryawaittasks.recent") { _ = try await tasks.recent(limit: 20) }
        await attempt("tryawaittasks.events") { _ = try await tasks.events(of: task.id) }
        await attempt("tryawaittasks.newestEvents") { _ = try await tasks.newestEvents(of: task.id) }
        await attempt("tryawaittasks.recoverInterrupted") { _ = try await tasks.recoverInterrupted() }
        #expect(failures.isEmpty, "corrupt rows must not fail a read: \(failures)")
        let good = try await routines.list()
        #expect(good.count >= 4, "readable rows still list, got \(good.count)")
        try await database.close()
    }

    @Test func aDatabaseThatIsGarbageIsSetAsideAndReplaced() async throws {
        for (label, bytes) in [("garbage", Data(repeating: 0xAB, count: 50_000)), ("zero length", Data()), ("text", Data("SQLite format 3\u{0}".utf8) + Data(repeating: 0x41, count: 5_000))] {
            let home = try Stress.home("res-garbage-db")
            defer { try? FileManager.default.removeItem(at: home.root) }
            try FileManager.default.createDirectory(at: home.data, withIntermediateDirectories: true)
            try bytes.write(to: home.database)
            let database = try await withDeadline(30) { try await RickDatabase.open(directory: home.data) }
            let routines = RoutineStore(database: database)
            _ = try await routines.add(reminder("after \(label)", at: noon.addingTimeInterval(120)), now: noon, system: TimeZone(identifier: "UTC")!)
            #expect(try await routines.list().count == 1)
            let aside = try FileManager.default.contentsOfDirectory(atPath: home.data.path).filter { $0.contains(".corrupt-") }
            if !bytes.isEmpty { #expect(!aside.isEmpty, "\(label): the unreadable file stays recoverable") }
            try await database.close()
        }
    }

    @Test func theDatabaseFileDeletedUnderARunningStore() async throws {
        let rig = try await StressRig("res-deleted")
        defer { Task { await rig.cleanUp() } }
        let store = rig.routines
        for index in 0..<20 { _ = try await store.add(reminder("before \(index)", at: noon.addingTimeInterval(3600)), now: noon, system: TimeZone(identifier: "UTC")!) }
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: rig.home.database.path + suffix) }
        let outcomes = OSAllocatedUnfairLock(initialState: (ok: 0, failed: 0))
        try await withDeadline(60) {
            for index in 0..<50 {
                do {
                    _ = try await store.add(reminder("after \(index)", at: noon.addingTimeInterval(3600)), now: noon, system: TimeZone(identifier: "UTC")!)
                    _ = try await store.list()
                    outcomes.withLock { $0.ok += 1 }
                } catch { outcomes.withLock { $0.failed += 1 } }
            }
            await rig.engine.tick()
        }
        Stress.report("database deleted mid-run", "\(outcomes.withLock { $0.ok }) ops ok, \(outcomes.withLock { $0.failed }) refused, no crash or hang")
        let reopened = try await RickDatabase.open(directory: rig.home.data)
        let fresh = RoutineStore(database: reopened)
        #expect(try await fresh.list().isEmpty, "a new launch starts from an empty database")
        _ = try await fresh.add(reminder("new life", at: noon.addingTimeInterval(120)), now: noon, system: TimeZone(identifier: "UTC")!)
        try await reopened.close()
    }

    @Test func anotherProcessHoldsTheDatabaseLock() async throws {
        let home = try Stress.home("res-locked")
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.prepare()
        let database = try await RickDatabase.open(directory: home.data)
        let routines = RoutineStore(database: database)
        _ = try await routines.add(reminder("seed", at: noon.addingTimeInterval(600)), now: noon, system: TimeZone(identifier: "UTC")!)
        for hold in [3, 13] {
            let process = Process(), input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = [home.database.path]
            process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run()
            input.fileHandleForWriting.write(Data("PRAGMA busy_timeout=0;\nBEGIN EXCLUSIVE;\n.system sleep \(hold)\nCOMMIT;\n".utf8))
            try input.fileHandleForWriting.close()
            try await Task.sleep(for: .milliseconds(700))
            let readSpeed = try await timed { _ = try await routines.list(); _ = try await routines.nextDue() }.seconds
            let (outcome, seconds) = await timed { () async -> String in
                do { _ = try await withDeadline(40) { try await routines.add(reminder("during \(hold)", at: noon.addingTimeInterval(900)), now: noon, system: TimeZone(identifier: "UTC")!) }; return "waited and wrote" }
                catch { return "refused: \(error.localizedDescription.prefix(60))" }
            }
            process.waitUntilExit()
            Stress.report("db exclusive lock held \(hold) s by another process", String(format: "read during lock %.0f ms; write %@ after %.1f s", readSpeed * 1000, outcome, seconds))
            #expect(readSpeed < 1, "reads are not blocked by another writer in WAL mode")
            if hold == 3 { #expect(outcome == "waited and wrote" && seconds < 8, "a short lock is waited out, not failed: \(outcome)") }
            else { #expect(seconds < 20, "a long lock gives up or finishes, never hangs: \(seconds) s") }
        }
        #expect(try await routines.list().count >= 2)
        let check = try await database.reader.read { try String.fetchOne($0, sql: "PRAGMA integrity_check")! }
        #expect(check == "ok")
        try await database.close()
    }

    @Test func diskFullOnTheDatabaseAndOnSettings() async throws {
        let home = try Stress.home("res-full")
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.prepare()
        let database = try await RickDatabase.open(directory: home.data)
        let routines = RoutineStore(database: database), tasks = TaskStore(database: database), sessions = SessionManager(database: database)
        let zone = TimeZone(identifier: "UTC")!
        for index in 0..<30 { _ = try await routines.add(reminder("seed \(index)", at: noon.addingTimeInterval(600)), now: noon, system: zone) }
        let segment = try await sessions.createSideChat(title: "Chat")
        try await database.writer.write { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count")!
            try db.execute(sql: "PRAGMA max_page_count = \(pages)")
        }
        var refusals = 0, wrote = 0
        for index in 0..<400 {
            do {
                _ = try await routines.add(reminder(String(repeating: "full \(index) ", count: 15), at: noon.addingTimeInterval(700)), now: noon, system: zone); wrote += 1
                try await sessions.append(role: .user, content: [.text(String(repeating: "x", count: 4_000))], status: .complete, to: segment); wrote += 1
                _ = try await tasks.create(TaskRecord(origin: "cli", goal: String(repeating: "g", count: 2_000)), events: [.textDelta(text: String(repeating: "e", count: 4_000))]); wrote += 1
            } catch {
                refusals += 1
                if refusals == 1 { #expect(error is DiskFullError, "a full disk reads as words a person can act on, got \(type(of: error)): \(error.localizedDescription)") }
            }
        }
        #expect(refusals > 0, "the simulated disk filled")
        let intact = try await database.reader.read { try String.fetchOne($0, sql: "PRAGMA integrity_check")! }
        #expect(intact == "ok")
        _ = try await routines.list()
        try await database.writer.write { try $0.execute(sql: "PRAGMA max_page_count = 1073741823") }
        _ = try await routines.add(reminder("room again", at: noon.addingTimeInterval(900)), now: noon, system: zone)
        try await database.close()

        let settingsHome = try Stress.home("res-full-settings")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: settingsHome.root.path); try? FileManager.default.removeItem(at: settingsHome.root) }
        let file = ConfigFile(url: settingsHome.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        file.start()
        try file.update { $0 = (try? SettingsSchema.byKey["day_start_hour"]!.write(.int(5), into: $0)) ?? $0 }
        let before = try Data(contentsOf: settingsHome.settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: settingsHome.root.path)
        #expect(throws: (any Error).self) { try file.update { $0 = (try? SettingsSchema.byKey["day_start_hour"]!.write(.int(9), into: $0)) ?? $0 } }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: settingsHome.root.path)
        #expect(try Data(contentsOf: settingsHome.settings) == before, "a failed save leaves settings.json as it was")
        #expect(DiskFull.mapped(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), saving: "x") is DiskFullError)
        Stress.report("disk full (SQLITE_FULL via max_page_count) + unwritable settings folder", "\(refusals) refused writes, \(wrote) landed, integrity ok, recovered after space returned")
    }
}
