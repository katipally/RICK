import Foundation
import GRDB
import RChat
import RHome

public enum MissedPolicy: String, Codable, Sendable, CaseIterable {
    /// Rick was off or asleep at the scheduled time: run once on return, however many times it was missed.
    case run
    /// Skip a run that is later than `Routine.grace`, and wait for the next time.
    case skip
}

/// A check made in code before any model runs. A routine whose check finds nothing new costs no tokens.
public enum RoutineCheck: Codable, Sendable, Equatable {
    case fileChanged(path: String)
    /// Events starting within the next `hours` were added, moved, renamed or removed, or one came into that window.
    case calendarChanged(hours: Int)
    /// Any of Rick's own tasks, other than routine runs, completed or failed.
    case taskFinished

    public static let defaultLookAhead = 24, maxLookAhead = 24 * 14

    /// A check that reads only the file system. The others need a source, so their first reading is the baseline.
    public func fingerprint() -> String? {
        if case .fileChanged(let path) = self { FileFingerprint.of(path) } else { nil }
    }

    public var summary: String {
        switch self {
        case .fileChanged(let path): String(localized: "when \((path as NSString).abbreviatingWithTildeInPath) changes", bundle: .module, comment: "Quiet check summary after: runs only; the argument is a file path")
        case .calendarChanged(let hours): String(localized: "when the next \(hours) hours of calendar change", bundle: .module, comment: "Quiet check summary after: runs only")
        case .taskFinished: String(localized: "when one of Rick's tasks finishes", bundle: .module, comment: "Quiet check summary after: runs only")
        }
    }
}

public struct RoutineDraft: Codable, Sendable, Equatable {
    public var name: String
    public var prompt: String
    public var schedule: RoutineSchedule
    /// An IANA identifier, or nil to follow this Mac's zone.
    public var zone: String?
    public var missed: MissedPolicy
    public var check: RoutineCheck?
    public init(name: String, prompt: String, schedule: RoutineSchedule, zone: String? = nil, missed: MissedPolicy = .run, check: RoutineCheck? = nil) {
        self.name = name; self.prompt = prompt; self.schedule = schedule; self.zone = zone; self.missed = missed; self.check = check
    }
}

public struct RoutineRun: Codable, Sendable, Equatable, Identifiable {
    public static let nothingChanged = "Nothing changed."
    /// `ran` started a task, `quiet` found nothing to do and cost no model call, `skipped` did not run, with the reason in `note`.
    public enum Kind: String, Codable, Sendable { case ran, quiet, skipped }
    public var id: Int64
    public var routineID: String
    public var slotAt: Date
    public var startedAt: Date
    public var kind: Kind
    public var note: String
    public var taskID: TaskID?
    public var taskStatus: TaskStatus?
    public var taskOutcome: TaskOutcome?
    /// What the run's task could not do because routines cannot approve on their own, in one line. Nil when nothing was declined.
    public var taskBlocked: String?
}

public struct Routine: Codable, Sendable, Equatable, Identifiable {
    /// A run later than this after its time counts as missed.
    public static let grace: TimeInterval = 600
    public static let origin = "routine"
    public var id: String
    public var name: String
    public var prompt: String
    public var schedule: RoutineSchedule
    public var zone: String?
    public var missed: MissedPolicy
    public var check: RoutineCheck?
    public var enabled: Bool
    public var nextAt: Date?
    public var createdAt: Date
    public var lastRun: RoutineRun?
    /// What this routine may do without asking while nobody is here. Expired entries are kept until the next change and ignored.
    public var grants: [ApprovalGrant] = []

    public func timeZone(system: TimeZone) -> TimeZone { zone.flatMap(TimeZone.init(identifier:)) ?? system }
}

extension Notification.Name {
    /// A routine or wait was added, switched on or made due, so the scheduler's next wake may need to come sooner.
    public static let rickScheduleChanged = Notification.Name("RickScheduleChanged")
}

extension NotificationCenter {
    public func announceScheduleChange() { post(name: .rickScheduleChanged, object: nil) }
}

/// Routines and the record of every run. A slot, one scheduled instant of one routine, is claimed by inserting its run row, and that row is unique,
/// so no clock change, restart or race can start the same slot twice.
public actor RoutineStore {
    public static let maxRoutines = 100
    public static let keptRunLimit = 50
    private let writer: any DatabaseWriter
    private static let active = "('queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused')"

    public init(database: RickDatabase) { writer = database.writer }

    static func install(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE routines (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                prompt TEXT NOT NULL,
                schedule_json TEXT NOT NULL,
                zone TEXT,
                computed_zone TEXT,
                missed TEXT NOT NULL,
                check_json TEXT,
                check_state TEXT,
                enabled INTEGER NOT NULL,
                next_at DATETIME,
                created_at DATETIME NOT NULL,
                updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX routines_due ON routines (next_at) WHERE enabled = 1 AND next_at IS NOT NULL")
        try db.execute(sql: """
            CREATE TABLE routine_runs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                routine_id TEXT NOT NULL REFERENCES routines(id) ON DELETE CASCADE,
                slot_at DATETIME NOT NULL,
                started_at DATETIME NOT NULL,
                kind TEXT NOT NULL,
                note TEXT NOT NULL,
                task_id TEXT,
                UNIQUE (routine_id, slot_at)
            )
            """)
        try db.execute(sql: "CREATE INDEX routine_runs_task ON routine_runs (task_id) WHERE task_id IS NOT NULL")
    }

    // MARK: editing

    /// Throws what `add` would throw about the draft itself, so a person is never asked to approve one that cannot be stored.
    public static func validate(_ draft: RoutineDraft, now: Date = .now) throws {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines), prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.count), !name.contains(where: \.isNewline) else { throw RoutineError(String(localized: "A routine name takes 1 to 80 characters on one line.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        guard (1...6000).contains(prompt.count) else { throw RoutineError(String(localized: "A routine prompt takes 1 to 6,000 characters.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        try draft.schedule.validate()
        if let zone = draft.zone, TimeZone(identifier: zone) == nil { throw RoutineError(String(localized: "\(zone) is not a time zone name such as Europe/Berlin.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        if case .once(let date) = draft.schedule, date <= now { throw RoutineError(String(localized: "That time has already passed.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        switch draft.check {
        case .fileChanged(let path)?: if !path.hasPrefix("/") || path.count > 1024 { throw RoutineError(String(localized: "A watched file needs an absolute path.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        case .calendarChanged(let hours)?: if !(1...RoutineCheck.maxLookAhead).contains(hours) { throw RoutineError(String(localized: "A calendar look-ahead takes 1 to \(RoutineCheck.maxLookAhead) hours.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        case .taskFinished?, nil: break
        }
    }

    public func add(_ draft: RoutineDraft, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws -> Routine {
        try Self.validate(draft, now: now)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines), prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? system
        let schedule = String(decoding: try Self.encoder.encode(draft.schedule), as: UTF8.self)
        let check = try draft.check.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }
        let added = try await writer.shieldedWrite { db in
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines")! < Self.maxRoutines else { throw RoutineError("Rick keeps at most \(Self.maxRoutines) routines. Remove one first.") }
            let id = "r_" + UUID().uuidString.prefix(8).lowercased()
            try db.execute(sql: """
                INSERT INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, check_json, check_state, enabled, next_at, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
                """, arguments: [id, name, prompt, schedule, draft.zone, draft.zone == nil ? system.identifier : nil, draft.missed.rawValue, check, draft.check?.fingerprint(),
                                 draft.schedule.next(after: now, in: zone), now, now])
            return try Self.fetch(db, id: id)!
        }
        NotificationCenter.default.announceScheduleChange()
        return added
    }

    /// Replaces a routine's name, prompt, schedule, zone, missed policy and check, and switches it on or off when `enabled` is given. Throws what `add` would throw about the draft.
    /// The next time moves only when the schedule, the zone or the on switch changed, so renaming a routine that is about to run does not push it back. A changed check starts from a fresh baseline.
    public func update(_ id: String, _ draft: RoutineDraft, enabled: Bool? = nil, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws -> Routine {
        try Self.validate(draft, now: now)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines), prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? system
        let schedule = String(decoding: try Self.encoder.encode(draft.schedule), as: UTF8.self)
        let check = try draft.check.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }
        let updated = try await writer.shieldedWrite { db in
            guard let old = try Self.fetch(db, id: id) else { throw RoutineError("No routine \(id).") }
            let on = enabled ?? old.enabled
            let moved = draft.schedule != old.schedule || draft.zone != old.zone || on != old.enabled
            let next = on ? (moved ? draft.schedule.next(after: now, in: zone) : old.nextAt) : nil
            try db.execute(sql: """
                UPDATE routines SET name = ?, prompt = ?, schedule_json = ?, zone = ?, computed_zone = ?, missed = ?, check_json = ?,
                    check_state = CASE WHEN ? THEN check_state ELSE ? END, enabled = ?, next_at = ?, updated_at = ? WHERE id = ?
                """, arguments: [name, prompt, schedule, draft.zone, draft.zone == nil ? system.identifier : nil, draft.missed.rawValue, check,
                                 draft.check == old.check, draft.check?.fingerprint(), on, next, now, id])
            return try Self.fetch(db, id: id)!
        }
        NotificationCenter.default.announceScheduleChange()
        return updated
    }

    public func setEnabled(_ id: String, _ enabled: Bool, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws {
        try await writer.shieldedWrite { db in
            guard let routine = try Self.fetch(db, id: id) else { throw RoutineError("No routine \(id).") }
            let next = enabled ? routine.schedule.next(after: now, in: routine.timeZone(system: system)) : nil
            if enabled, next == nil { throw RoutineError(String(localized: "That time has passed. Remove the routine and add a new one.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            try db.execute(sql: "UPDATE routines SET enabled = ?, next_at = ?, computed_zone = ?, updated_at = ? WHERE id = ?",
                           arguments: [enabled, next, routine.zone == nil ? system.identifier : nil, now, id])
        }
        NotificationCenter.default.announceScheduleChange()
    }

    public func remove(_ id: String) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "DELETE FROM routines WHERE id = ?", arguments: [id])
            guard db.changesCount == 1 else { throw RoutineError("No routine \(id).") }
        }
    }

    /// Adds grants to a routine, replacing one that covers the same action and place, and drops expired ones. Throws when there is no such routine. O(grants).
    public func grant(_ id: String, _ added: [ApprovalGrant], now: Date = .now) async throws {
        try await changeGrants(id, now: now) { grants in
            let ids = Set(added.map(\.id))
            grants.removeAll { ids.contains($0.id) }
            grants += added.filter { $0.lifetime != .once }
        }
    }

    /// Removes the grants with these ids from a routine, or all of them when `ids` is nil.
    public func revoke(_ id: String, grants ids: Set<String>?, now: Date = .now) async throws {
        try await changeGrants(id, now: now) { grants in if let ids { grants.removeAll { ids.contains($0.id) } } else { grants = [] } }
    }

    private func changeGrants(_ id: String, now: Date, _ change: @Sendable (inout [ApprovalGrant]) -> Void) async throws {
        try await writer.shieldedWrite { db in
            guard let routine = try Self.fetch(db, id: id) else { throw RoutineError("No routine \(id).") }
            var grants = routine.grants.filter { $0.isLive(at: now) }
            change(&grants)
            try db.execute(sql: "UPDATE routines SET grants_json = ? WHERE id = ?", arguments: [String(decoding: try Self.encoder.encode(grants), as: UTF8.self), id])
        }
        NotificationCenter.default.announceScheduleChange()
    }

    /// Makes an enabled routine due now. It runs at the next scheduler tick, through the same rules as any other run.
    public func runNow(_ id: String, now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routines SET next_at = ?, updated_at = ? WHERE id = ? AND enabled = 1", arguments: [now, now, id])
            guard db.changesCount == 1 else { throw RoutineError("No enabled routine \(id).") }
        }
        NotificationCenter.default.announceScheduleChange()
    }

    // MARK: reading

    /// Oldest first. At most `maxRoutines` rows, each with its newest run.
    public func list() async throws -> [Routine] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: Self.select + " ORDER BY r.created_at, r.id").compactMap(Self.readable) }
    }

    /// The routine a task was started for. O(log n) on `routine_runs_task`.
    public func routineID(of task: TaskID) async throws -> String? {
        try await writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT routine_id FROM routine_runs WHERE task_id = ?", arguments: [task]) }
    }

    public func routine(_ id: String) async throws -> Routine? { try await writer.shieldedRead { db in try Self.fetch(db, id: id) } }

    /// Newest first. O(log n + limit) on the routine's run rows.
    public func runs(of id: String, limit: Int = 20) async throws -> [RoutineRun] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: Self.runSelect + " WHERE u.routine_id = ? ORDER BY u.id DESC LIMIT ?", arguments: [id, max(limit, 0)]).map(Self.run) }
    }

    /// Enabled routines whose time has come, earliest first. O(log n + limit) on `routines_due`.
    public func due(now: Date, limit: Int = 20) async throws -> [Routine] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: Self.select + " WHERE r.enabled = 1 AND r.next_at <= ? ORDER BY r.next_at LIMIT ?", arguments: [now, limit]).compactMap(Self.readable) }
    }

    /// When the earliest enabled routine comes due, nil when none is scheduled. O(log n) on `routines_due`.
    public func nextDue() async throws -> Date? {
        try await writer.shieldedRead { db in try Date.fetchOne(db, sql: "SELECT MIN(next_at) FROM routines WHERE enabled = 1 AND next_at IS NOT NULL") }
    }

    /// Whether an earlier run of this routine is still going, which makes the new one overlap it.
    public func isRunning(_ id: String) async throws -> Bool {
        try await writer.shieldedRead { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routine_runs u JOIN tasks t ON t.id = u.task_id WHERE u.routine_id = ? AND t.status IN \(Self.active))", arguments: [id])! }
    }

    public func runningCount() async throws -> Int {
        try await writer.shieldedRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE origin = ? AND status IN \(Self.active)", arguments: [Routine.origin])! }
    }

    public func checkState(_ id: String) async throws -> String? {
        try await writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT check_state FROM routines WHERE id = ?", arguments: [id]) }
    }

    // MARK: scheduling

    /// Claims a slot: records its run and moves `next_at` on, in one transaction. Returns the run's id, or nil when the slot was already claimed,
    /// in which case only `next_at` moves. `next` nil ends a once routine.
    public func settle(_ id: String, slot: Date, next: Date?, kind: RoutineRun.Kind, note: String, checkState: String? = nil, now: Date) async throws -> Int64? {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routines SET next_at = ?, check_state = COALESCE(?, check_state), updated_at = ? WHERE id = ?", arguments: [next, checkState, now, id])
            try db.execute(sql: "INSERT OR IGNORE INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES (?, ?, ?, ?, ?)", arguments: [id, slot, now, kind.rawValue, note])
            guard db.changesCount == 1 else { return nil }
            let run = db.lastInsertedRowID
            try db.execute(sql: "DELETE FROM routine_runs WHERE routine_id = ? AND id <= COALESCE((SELECT id FROM routine_runs WHERE routine_id = ? ORDER BY id DESC LIMIT 1 OFFSET ?), 0)", arguments: [id, id, Self.keptRunLimit])
            return run
        }
    }

    /// Ties a claimed run to its task, or turns it into a skip when the task could not start.
    public func attach(_ run: Int64, task: TaskID?, failure: String? = nil) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_runs SET task_id = ?, kind = ?, note = COALESCE(?, note) WHERE id = ?", arguments: [task, failure == nil ? RoutineRun.Kind.ran.rawValue : RoutineRun.Kind.skipped.rawValue, failure, run])
        }
    }

    /// After a backwards clock change, a routine's stored time may lie beyond its schedule's next time: pull it back. A slot that already ran is claimed
    /// and cannot run again. O(R).
    public func reanchor(now: Date, system: TimeZone) async throws {
        try await writer.shieldedWrite { db in
            for routine in try Row.fetchAll(db, sql: Self.select + " WHERE r.enabled = 1 AND r.next_at > ?", arguments: [now]).map(Self.routine) {
                guard let stored = routine.nextAt, let expected = routine.schedule.next(after: now, in: routine.timeZone(system: system)), stored > expected else { continue }
                try db.execute(sql: "UPDATE routines SET next_at = ? WHERE id = ?", arguments: [expected, routine.id])
            }
        }
    }

    /// Routines that follow this Mac's zone get their next time from the new zone. Missed runs are not made up. O(R) when one needs it; a tick with none costs a read, not the write lock.
    public func rezone(now: Date, system: TimeZone) async throws {
        let needed = try await writer.shieldedRead { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routines r WHERE r.enabled = 1 AND r.zone IS NULL AND COALESCE(r.computed_zone, '') <> ?)", arguments: [system.identifier])
        }
        guard needed == true else { return }
        try await writer.shieldedWrite { db in
            for routine in try Row.fetchAll(db, sql: Self.select + " WHERE r.enabled = 1 AND r.zone IS NULL AND COALESCE(r.computed_zone, '') <> ?", arguments: [system.identifier]).map(Self.routine) {
                try db.execute(sql: "UPDATE routines SET next_at = ?, computed_zone = ? WHERE id = ?", arguments: [routine.schedule.next(after: now, in: system), system.identifier, routine.id])
            }
        }
    }

    /// A run claimed but never given a task lost its process before it began. It is marked skipped and not retried, so nothing can run twice.
    public func reconcile() async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_runs SET kind = 'skipped', note = 'Rick quit before this run started.' WHERE kind = 'ran' AND task_id IS NULL")
        }
    }

    // MARK: rows

    private static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = .sortedKeys; return encoder }()
    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()

    /// The first line of a task report that starts with `BlockedRun.lead`, read from the task itself so a run that ended before it was attached to its task is still seen.
    private static let blocked = "CASE WHEN t.report LIKE '\(BlockedRun.lead)%' THEN substr(t.report, 1, instr(t.report || char(10), char(10)) - 1) END AS task_blocked"
    private static let runSelect = "SELECT u.*, t.status AS task_status, t.outcome AS task_outcome, \(blocked) FROM routine_runs u LEFT JOIN tasks t ON t.id = u.task_id"
    private static let select = """
        SELECT r.*, u.id AS run_id, u.slot_at, u.started_at, u.kind, u.note, u.task_id, t.status AS task_status, t.outcome AS task_outcome, \(blocked)
        FROM routines r
        LEFT JOIN routine_runs u ON u.id = (SELECT MAX(id) FROM routine_runs WHERE routine_id = r.id)
        LEFT JOIN tasks t ON t.id = u.task_id
        """

    private static func fetch(_ db: Database, id: String) throws -> Routine? {
        try Row.fetchOne(db, sql: select + " WHERE r.id = ?", arguments: [id]).map(routine)
    }

    private static func run(_ row: Row) throws -> RoutineRun {
        RoutineRun(id: row["id"], routineID: row["routine_id"], slotAt: row["slot_at"], startedAt: row["started_at"], kind: RoutineRun.Kind(rawValue: row["kind"]) ?? .skipped, note: row["note"],
                   taskID: row["task_id"], taskStatus: (row["task_status"] as String?).flatMap(TaskStatus.init), taskOutcome: (row["task_outcome"] as String?).flatMap(TaskOutcome.init), taskBlocked: row["task_blocked"])
    }

    /// A row that no longer decodes is skipped and logged, never fatal.
    private static func readable(_ row: Row) -> Routine? {
        do { return try routine(row) } catch { RickLog.error("Skipped unreadable routine \(row["id"] as String): \(error.localizedDescription)"); return nil }
    }

    private static func routine(_ row: Row) throws -> Routine {
        let last = (row["run_id"] as Int64?).map { id in
            RoutineRun(id: id, routineID: row["id"], slotAt: row["slot_at"], startedAt: row["started_at"], kind: RoutineRun.Kind(rawValue: row["kind"]) ?? .skipped, note: row["note"],
                       taskID: row["task_id"], taskStatus: (row["task_status"] as String?).flatMap(TaskStatus.init), taskOutcome: (row["task_outcome"] as String?).flatMap(TaskOutcome.init), taskBlocked: row["task_blocked"])
        }
        return Routine(id: row["id"], name: row["name"], prompt: row["prompt"], schedule: try decoder.decode(RoutineSchedule.self, from: Data((row["schedule_json"] as String).utf8)),
                       zone: row["zone"], missed: MissedPolicy(rawValue: row["missed"]) ?? .run,
                       check: try (row["check_json"] as String?).map { try decoder.decode(RoutineCheck.self, from: Data($0.utf8)) },
                       enabled: row["enabled"], nextAt: row["next_at"], createdAt: row["created_at"], lastRun: last,
                       grants: (try? decoder.decode([ApprovalGrant].self, from: Data((row["grants_json"] as String? ?? "[]").utf8))) ?? [])
    }
}
