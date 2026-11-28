import Foundation
import GRDB
import RSync
import RStore
import Testing
@testable import RPhone

struct RoutineClaimsTests {
    private let created = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    private func routine(_ store: RoutineStore, _ name: String = "Digest", options: RoutineOptions = RoutineOptions(location: .anyDevice), check: RoutineCheck? = nil) async throws -> Routine {
        try await store.add(RoutineDraft(name: name, prompt: "Read my calendar", schedule: .every(seconds: 3_600), zone: "UTC", check: check, options: options), now: created, system: utc)
    }

    private func claims(_ database: RickDatabase, _ sync: FakeSync, at time: Date) -> RoutineClaims {
        RoutineClaims(database: database, sync: sync, deviceName: "Ada's iPhone", now: { time })
    }

    private struct Stored: Sendable { var id: Int64, device: String?, kind: String, note: String, skip: String?, summary: String?, verdict: String?, read: Bool }

    private func rows(_ database: RickDatabase) async throws -> [Stored] {
        try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT id, device, kind, note, skip, summary, verdict, read FROM routine_runs ORDER BY id").map {
                Stored(id: $0["id"], device: $0["device"], kind: $0["kind"], note: $0["note"], skip: $0["skip"], summary: $0["summary"], verdict: $0["verdict"], read: $0["read"])
            }
        }
    }

    @Test func aPhoneOffersOnlyAnOverdueUnclaimedSlotOfARoutineThatMayRunAnywhereAndHasNoCheck() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database), sync = FakeSync()
        let anywhere = try await routine(store, "Anywhere")
        _ = try await routine(store, "Mac only", options: RoutineOptions())
        _ = try await routine(store, "Watching", check: .taskFinished)
        let slot = try #require(anywhere.nextAt)
        #expect(await claims(database, sync, at: slot.addingTimeInterval(RoutineClaims.overdue - 1)).claimable().isEmpty, "the Mac gets its own chance first")
        let due = await claims(database, sync, at: slot.addingTimeInterval(RoutineClaims.overdue + 1)).claimable()
        #expect(due.map(\.routine.id) == [anywhere.id] && due.map(\.slot) == [slot])
        try await database.writer.write { try $0.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES (?, ?, ?, 'ran', '')", arguments: [anywhere.id, slot, slot]) }
        #expect(await claims(database, sync, at: slot.addingTimeInterval(RoutineClaims.overdue + 1)).claimable().isEmpty, "a claimed slot is never offered again")
    }

    @Test func aMacHeardFromLatelyKeepsItsRoutinesAndAnOldHeartbeatDoesNot() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database), sync = FakeSync()
        let anywhere = try await routine(store)
        let now = try #require(anywhere.nextAt).addingTimeInterval(RoutineClaims.overdue + 1)
        try await database.writer.write { try $0.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at) VALUES ('mac', 'Mac', 'macos', 'online', ?)", arguments: [now.addingTimeInterval(-RoutineClaims.macFresh + 5)]) }
        #expect(await claims(database, sync, at: now).claimable().isEmpty)
        try await database.writer.write { try $0.execute(sql: "UPDATE presence SET heartbeat_at = ?", arguments: [now.addingTimeInterval(-RoutineClaims.macFresh - 5)]) }
        #expect(await claims(database, sync, at: now).claimable().count == 1)
    }

    @Test func aClaimIsWonOnlyWhenICloudSavesItAndLostOrOfflineLeavesNothingBehind() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database), sync = FakeSync()
        let made = try await routine(store)
        let slot = try #require(made.nextAt), now = slot.addingTimeInterval(RoutineClaims.overdue + 1)
        let phone = claims(database, sync, at: now)
        let offered = try #require(await phone.claimable().first)

        sync.answers(.saved)
        guard case .won(let run) = await phone.claim(offered) else { Issue.record("not won"); return }
        let won = try #require(try await rows(database).first)
        #expect(won.id == run && won.device == "Ada's iPhone" && won.kind == "ran" && won.note == "Ran on Ada's iPhone.")
        #expect(sync.flushedBatches == [[SyncKey(.routineRun, SyncName.routineRun(routine: made.id, slot: slot))]])
        #expect(await phone.claim(offered) == .lost, "the same slot cannot be claimed twice on one device")

        let other = try RickDatabase.inMemory(), otherStore = RoutineStore(database: other)
        let again = try await routine(otherStore)
        let secondPhone = claims(other, FakeSync(answer: .conflict), at: now)
        let slotOfOther = try #require(await secondPhone.claimable().first)
        #expect(slotOfOther.routine.id == again.id)
        #expect(await secondPhone.claim(slotOfOther) == .lost)
        #expect(try await rows(other).isEmpty, "a lost claim leaves the slot free for the winner's row")
        let offline = claims(other, FakeSync(answer: .failed("no network")), at: now)
        #expect(await offline.claim(slotOfOther) == .offline)
        #expect(try await rows(other).isEmpty, "two devices must never run one slot, so an unreachable iCloud claims nothing")

        try await store.setEnabled(made.id, false, now: now, system: utc)
        #expect(await phone.claim(offered) == .gone, "a routine switched off meanwhile is not run")
    }

    @Test func aFinishedRunKeepsItsResultAndAFailedOneNamesWhyAndIsNotLeftUnread() async throws {
        let database = try RickDatabase.inMemory(), store = RoutineStore(database: database), sync = FakeSync()
        let made = try await routine(store)
        let slot = try #require(made.nextAt), now = slot.addingTimeInterval(RoutineClaims.overdue + 1)
        let phone = claims(database, sync, at: now)
        let offered = try #require(await phone.claimable().first)
        guard case .won(let run) = await phone.claim(offered) else { Issue.record("not won"); return }

        await phone.finish(offered, run: run, summary: "  Nothing on today.  ", verdict: .quiet, failed: false)
        var row = try #require(try await rows(database).first)
        #expect(row.summary == "Nothing on today." && row.verdict == "quiet" && row.kind == "ran" && row.skip == nil && !row.read)
        #expect(try await store.unreadCount() == 1)

        await phone.finish(offered, run: run, summary: "It ran out of background time.", verdict: nil, failed: true, skip: .interrupted)
        row = try #require(try await rows(database).first)
        #expect(row.kind == "skipped" && row.skip == "interrupted" && row.summary == "It ran out of background time." && row.read)
        #expect(try await store.unreadCount() == 0, "a run that failed has no result to read")

        await phone.finish(offered, run: run, summary: "", verdict: nil, failed: false)
        #expect(try await rows(database).first?.summary == "No report.")
    }
}
