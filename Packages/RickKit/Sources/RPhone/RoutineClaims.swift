import Foundation
import GRDB
import RHome
import RStore
import RSync

/// Who runs a slot of a routine that may run on any device. A slot is one row of `routine_runs`, named in iCloud `run-<routine>-<slot>`, so two devices that claim it write the same record
/// and the save that reaches iCloud first wins: the other reads `conflict` from `flush` and does not run. The Mac claims by its own scheduler (`Engine.confirmSlot`); an iPhone claims
/// only a slot the Mac left unclaimed for longer than `overdue` while the Mac has not been heard from, and runs it as a short background run that it reports with `finish`.
public actor RoutineClaims {
    public struct Slot: Sendable, Equatable, Identifiable {
        public let routine: Routine
        public let slot: Date
        public var id: String { SyncName.routineRun(routine: routine.id, slot: slot) }
    }

    public enum Outcome: Sendable, Equatable {
        /// This device holds the slot and runs it; `run` is the row to give to `finish`.
        case won(run: Int64)
        /// Another device holds it, or it was already claimed.
        case lost
        /// iCloud cannot be reached, so nothing is claimed: two devices must never run one slot.
        case offline
        /// The routine changed or was removed since it was read.
        case gone
    }

    /// How long past its time a slot waits before a phone takes it, so a Mac that is awake and merely slow is not raced.
    public static let overdue: TimeInterval = 180
    /// A Mac heard from within this is presumed to run its own routines.
    public static let macFresh: TimeInterval = 600
    public static let page = 20
    /// A phone's short background run ends after this at the latest, which iOS enforces anyway.
    public static let shortRun: TimeInterval = 25

    private let database: RickDatabase
    private let store: RoutineStore
    private let sync: any Syncing
    private let deviceName: String
    private let now: @Sendable () -> Date

    /// `deviceName` is what the run row and Activity show as the one that ran it.
    public init(database: RickDatabase, sync: any Syncing, deviceName: String, now: @escaping @Sendable () -> Date = { .now }) {
        self.database = database; self.store = RoutineStore(database: database); self.sync = sync; self.deviceName = deviceName; self.now = now
    }

    /// Routines that may run anywhere, are on, have no check (a phone cannot read the Mac's mail or files), and whose slot is overdue and unclaimed, oldest first, while no Mac has been heard from lately.
    /// O(log n + k) on `routines_due` for the k due rows, then a seek on the run key each.
    public func claimable() async -> [Slot] {
        let stamp = now(), cutoff = stamp.addingTimeInterval(-Self.overdue), fresh = stamp.addingTimeInterval(-Self.macFresh)
        let found = try? await database.reader.read { db -> [String] in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM presence WHERE platform <> 'ios' AND heartbeat_at > ?)", arguments: [fresh]) == true { return [] }
            return try String.fetchAll(db, sql: """
                SELECT r.id FROM routines r WHERE r.enabled = 1 AND r.status = 'open' AND r.action = 'prompt' AND r.task_id IS NULL AND r.check_json IS NULL AND r.next_at <= ?
                    AND json_extract(r.options_json, '$.location') = 'anyDevice'
                    AND NOT EXISTS (SELECT 1 FROM routine_runs u WHERE u.routine_id = r.id AND u.slot_at = r.next_at)
                ORDER BY r.next_at LIMIT ?
                """, arguments: [cutoff, Self.page])
        }
        var slots: [Slot] = []
        for id in found ?? [] {
            if let routine = try? await store.routine(id), let at = routine.nextAt, routine.options.location == .anyDevice { slots.append(Slot(routine: routine, slot: at)) }
        }
        return slots
    }

    /// Records the claim and asks iCloud who holds it. Only `won` may run the routine.
    public func claim(_ slot: Slot) async -> Outcome {
        let stamp = now(), device = deviceName
        let inserted = try? await database.writer.mappedWrite { db -> Bool? in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routines WHERE id = ? AND enabled = 1 AND status = 'open')", arguments: [slot.routine.id]) == true else { return nil }
            try db.execute(sql: "INSERT OR IGNORE INTO routine_runs (routine_id, slot_at, started_at, kind, note, device, read) VALUES (?, ?, ?, 'ran', ?, ?, 1)",
                           arguments: [slot.routine.id, slot.slot, stamp, "Ran on \(device).", device])
            return db.changesCount == 1
        }
        guard let inserted else { return .gone }
        guard inserted else { return .lost }
        let key = SyncKey(.routineRun, SyncName.routineRun(routine: slot.routine.id, slot: slot.slot))
        switch await sync.flush([key])[key] {
        case .saved:
            guard let run = try? await runID(slot) else { return .gone }
            return .won(run: run)
        case .conflict:
            // The winner's row reaches this device through the fetch; ours is dropped so the unique slot is free for it.
            await drop(slot)
            await sync.fetchNow(.user)
            return .lost
        default:
            await drop(slot)
            return .offline
        }
    }

    /// Records how a claimed run ended: its result for the routine's thread and the verdict the model gave. A failure is recorded as such, with `skip` saying why. The row re-sends by itself.
    public func finish(_ slot: Slot, run: Int64, summary: String, verdict: RunVerdict?, failed: Bool, skip: RunSkip = .launchFailed) async {
        let text = String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(RoutineStore.summaryLimit))
        do {
            try await database.writer.mappedWrite { db in
                try db.execute(sql: "UPDATE routine_runs SET summary = ?, verdict = ?, read = ?, kind = ?, skip = ? WHERE id = ?",
                               arguments: [text.isEmpty ? "No report." : text, verdict?.rawValue, failed, failed ? "skipped" : "ran", failed ? skip.rawValue : nil, run])
            }
            NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil)
        } catch { RickLog.error("Could not record the result of a routine run on this device: \(RickLog.kind(error), privacy: .public)") }
    }

    private func runID(_ slot: Slot) async throws -> Int64? {
        try await database.reader.read { db in try Int64.fetchOne(db, sql: "SELECT id FROM routine_runs WHERE routine_id = ? AND slot_at = ?", arguments: [slot.routine.id, slot.slot]) }
    }

    private func drop(_ slot: Slot) async {
        _ = try? await database.writer.mappedWrite { db in try db.execute(sql: "DELETE FROM routine_runs WHERE routine_id = ? AND slot_at = ? AND device = ?", arguments: [slot.routine.id, slot.slot, deviceName]) }
    }
}
