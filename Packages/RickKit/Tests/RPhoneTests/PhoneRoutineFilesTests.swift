import Foundation
import GRDB
import RChat
import RStore
import RToolsCore
import Testing
@testable import RPhone

struct PhoneRoutineFilesTests {
    private let created = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let text = "---\nname: Morning brief\nschedule: weekdays 08:00\n---\nRead my calendar."

    private struct Stored: Sendable { var name: String, prompt: String, schedule: String, enabled: Bool, nextAt: Date?, text: String?, base: String?, at: Date?, error: String? }

    private func stored(_ database: RickDatabase, _ id: String) async throws -> Stored {
        try await database.reader.read { db in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT name, prompt, schedule_json, enabled, next_at, proposed_text, proposed_base, proposed_at, proposal_error FROM routines WHERE id = ?", arguments: [id]))
            return Stored(name: row["name"], prompt: row["prompt"], schedule: row["schedule_json"], enabled: row["enabled"], nextAt: row["next_at"], text: row["proposed_text"], base: row["proposed_base"], at: row["proposed_at"], error: row["proposal_error"])
        }
    }

    /// A routine the Mac synced as a file: its definition columns plus the file's path, hash and text.
    private func filed(_ database: RickDatabase, _ store: RoutineStore, text fileText: String) async throws -> Routine {
        let routine = try await store.add(RoutineDraft(name: "Morning brief", prompt: "Read my calendar.", schedule: .daily(hour: 8, minute: 0, weekdays: [2, 3, 4, 5, 6]), zone: "UTC"), now: created, system: utc)
        try await database.writer.write { try $0.execute(sql: "UPDATE routines SET file_path = ?, file_hash = ?, file_text = ? WHERE id = ?", arguments: ["routines/morning-brief.md", "abc123", fileText, routine.id]) }
        return routine
    }

    private func files(_ database: RickDatabase, _ store: RoutineStore) -> PhoneRoutineFiles {
        PhoneRoutineFiles(routines: store, database: database, now: { created }, zone: { utc })
    }

    @Test func anEditOnThePhoneStoresOnlyAProposalAndNeverTouchesTheDefinition() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database)
        let routine = try await filed(database, store, text: text)
        let changed = text.replacingOccurrences(of: "08:00", with: "07:30")
        let phone = files(database, store)
        let plan = try await phone.plan(changed, replacing: routine.id)
        #expect(!plan.isNew && plan.baseHash == "abc123" && plan.diff.contains("- schedule: weekdays 08:00") && plan.diff.contains("+ schedule: weekdays 07:30"))
        let outcome = try await phone.write(plan, recordingApproval: true)
        #expect(!outcome.applied && outcome.path == nil && outcome.id == routine.id)
        let row = try await stored(database, routine.id)
        #expect(row.text == changed && row.base == "abc123" && row.at == created && row.error == nil)
        let before = try #require(try await store.routine(routine.id))
        #expect(row.name == "Morning brief" && row.prompt == "Read my calendar." && before.schedule == routine.schedule && row.enabled, "the Mac decides what the file means, so the phone leaves the definition alone")
    }

    @Test func aNewRoutineListsAtOnceSwitchedOnWithItsProposalAndItsOwnId() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database)
        let phone = files(database, store)
        let plan = try await phone.plan(ScheduleTool.settingID("r_aaaaaaaa", in: text), replacing: nil)
        #expect(plan.isNew && plan.baseHash == nil && !plan.needsApproval)
        let outcome = try await phone.write(plan, recordingApproval: true)
        let row = try await stored(database, outcome.id)
        #expect(outcome.id != "r_aaaaaaaa" && row.name == "Morning brief" && row.enabled, "it is listed from the parsed file and starts on, as a routine Rick writes does")
        #expect(row.text?.contains("\nid: \(outcome.id)\n") == true && row.base == nil && row.at == created, "the proposal names the row it belongs to")
    }

    @Test func aProposalWithShellStepsAsksForApprovalOnItsFirstRun() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database)
        let withShell = "---\nname: Sync\nschedule: every 2h\nsteps:\n  - id: pull\n    run: rsync -a a b\n---\nTell me what changed."
        let plan = try await files(database, store).plan(withShell, replacing: nil)
        #expect(plan.needsApproval && plan.file.hasShell)
    }

    @Test func errorsComeBackWithLineNumbersAndStoreNothing() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database)
        let routine = try await filed(database, store, text: text)
        let broken = "---\nname: Morning brief\nschedul: weekdays 08:00\n---\nRead my calendar."
        do {
            _ = try await files(database, store).plan(broken, replacing: routine.id)
            Issue.record("a file with an unknown key was planned")
        } catch let failure as RoutineFileFailure {
            #expect(failure.issues.contains { $0.line == 3 })
        }
        let row = try await stored(database, routine.id)
        #expect(row.text == nil && row.at == nil)
    }

    @Test func onlyARoutineWithAFileOrAPendingProposalCanBeChanged() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database)
        let reminder = try await store.add(RoutineDraft(name: "Stretch", prompt: "", schedule: .once(created.addingTimeInterval(3_600)), action: .remind), now: created, system: utc)
        let phone = files(database, store)
        await #expect(throws: ChatError.self) { try await phone.plan(text, replacing: reminder.id) }
        await #expect(throws: ChatError.self) { try await phone.plan(text, replacing: "r_nothere") }
        await #expect(throws: ChatError.self) { try await phone.plan(text, replacing: "hb_main") }
    }

    @Test func readingWorksFromWhatTheMacLastSyncedWithoutAnyConnection() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database)
        let routine = try await filed(database, store, text: text)
        guard case .success(let file) = RoutineFile.parse(text, fileName: "morning-brief.md") else { Issue.record("the sample file does not parse"); return }
        let summary = try JSONEncoder().encode(file.summary(zone: utc, locale: Locale(identifier: "en_US"), now: created, needsApproval: false))
        try await database.writer.write { try $0.execute(sql: "UPDATE routines SET file_summary = ? WHERE id = ?", arguments: [String(decoding: summary, as: UTF8.self), routine.id]) }
        let snapshot = try #require(try await files(database, store).snapshot(routine.id))
        #expect(snapshot.path == "routines/morning-brief.md" && snapshot.hash == "abc123" && snapshot.text == text && snapshot.summary?.isBroken == false)
        #expect(try await files(database, store).snapshot("r_nothere") == nil)
    }
}
