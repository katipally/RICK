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
    /// A mail arrived or went (matching `query` in its subject or sender when given). Reads Rick's own index, so it needs Mail switched on under Sources.
    case mailChanged(query: String?)
    /// A message arrived or went (matching `query` in its text or chat when given). Needs Messages switched on under Sources.
    case messagesChanged(query: String?)
    /// An event whose title or location holds every word of `query` (any event when nil) starts within the next `minutes`. Fires once per event.
    case calendarLead(minutes: Int, query: String?)

    public static let maxLead = 24 * 60

    public static let defaultLookAhead = 24, maxLookAhead = 24 * 14, maxQuery = 80

    /// A check that reads only the file system. The others need a source, so their first reading is the baseline.
    public func fingerprint() -> String? {
        if case .fileChanged(let path) = self { FileFingerprint.of(path) } else { nil }
    }

    /// The word that names the kind of check, for an idempotency key and for saying where a run's context came from.
    public var kind: String {
        switch self {
        case .fileChanged: "file"
        case .calendarChanged: "calendar"
        case .calendarLead: "calendarLead"
        case .taskFinished: "task"
        case .mailChanged: "mail"
        case .messagesChanged: "messages"
        }
    }

    public var summary: String {
        switch self {
        case .fileChanged(let path): String(localized: "when \((path as NSString).abbreviatingWithTildeInPath) changes", bundle: .module, comment: "Quiet check summary after: runs only; the argument is a file path")
        case .calendarChanged(let hours): String(localized: "when the next \(hours) hours of calendar change", bundle: .module, comment: "Quiet check summary after: runs only")
        case .taskFinished: String(localized: "when one of Rick's tasks finishes", bundle: .module, comment: "Quiet check summary after: runs only")
        case .mailChanged(let query?): String(localized: "when mail about \(query) changes", bundle: .module, comment: "Quiet check summary after: runs only; the argument is a search word")
        case .mailChanged: String(localized: "when mail changes", bundle: .module, comment: "Quiet check summary after: runs only")
        case .messagesChanged(let query?): String(localized: "when messages about \(query) change", bundle: .module, comment: "Quiet check summary after: runs only; the argument is a search word")
        case .messagesChanged: String(localized: "when messages change", bundle: .module, comment: "Quiet check summary after: runs only")
        case .calendarLead(let minutes, let query?): String(localized: "\(minutes) minutes before an event about \(query)", bundle: .module, comment: "Quiet check summary after: runs only; the arguments are minutes and a search word")
        case .calendarLead(let minutes, nil): String(localized: "\(minutes) minutes before an event", bundle: .module, comment: "Quiet check summary after: runs only")
        }
    }
}

/// What a routine does when its time comes: `prompt` runs a model prompt as a task, `remind` surfaces a notice and waits for the person to finish or snooze it.
public enum RoutineAction: String, Codable, Sendable, CaseIterable { case prompt, remind }

/// Where a routine stands. Every routine is live while it is `open` or `snoozed`; a once routine that has run or been finished is `done`, and one cancelled is `dismissed`.
public enum RoutineStatus: String, Codable, Sendable { case open, snoozed, done, dismissed }

public struct RoutineDraft: Codable, Sendable, Equatable {
    /// A prompt routine's name, or a reminder's own words.
    public var name: String
    /// What a prompt routine runs each time. For a reminder, the reason Rick set it, which may be empty.
    public var prompt: String
    public var schedule: RoutineSchedule
    /// An IANA identifier, or nil to follow this Mac's zone.
    public var zone: String?
    public var missed: MissedPolicy
    public var check: RoutineCheck?
    public var action: RoutineAction
    /// A once reminder that ends in a timer's notice and is read aloud. Ignored unless `action` is `remind`.
    public var timer: Bool
    public var chatID: String?
    public var meetingID: String?
    /// For a reminder, the task that set it. For a prompt, the task that continues with the prompt when the time comes, which makes it a follow-up and takes a once schedule.
    public var taskID: TaskID?
    public var options: RoutineOptions
    public init(name: String, prompt: String, schedule: RoutineSchedule, zone: String? = nil, missed: MissedPolicy = .run, check: RoutineCheck? = nil,
                action: RoutineAction = .prompt, timer: Bool = false, chatID: String? = nil, meetingID: String? = nil, taskID: TaskID? = nil, options: RoutineOptions = RoutineOptions()) {
        self.name = name; self.prompt = prompt; self.schedule = schedule; self.zone = zone; self.missed = missed; self.check = check
        self.action = action; self.timer = timer; self.chatID = chatID; self.meetingID = meetingID; self.taskID = taskID; self.options = options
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
    /// What the run's task could not do without an approval, in one line. Nil when nothing was declined.
    public var taskBlocked: String?
    /// The run's result in a few lines, once it ended. Nil while it goes on and for a run that never started.
    public var summary: String?
    /// Whether the person has seen the result. Synced, so reading it on one device clears it on the others.
    public var read = false
    public var skip: RunSkip?
    /// The device that claimed the slot, a Mac or an iPhone.
    public var device: String?
    public var verdict: RunVerdict?
    /// 0 for the slot's own run, 1 for its first retry.
    public var attempt = 0
    public var isUnread: Bool { !read && summary != nil && kind == .ran }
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
    public var action: RoutineAction = .prompt
    public var status: RoutineStatus = .open
    public var timer = false
    /// When a reminder was last surfaced and the person has not yet finished it. Nil once finished, snoozed or not yet due.
    public var notifiedAt: Date?
    public var completedAt: Date?
    public var chatID: String?
    public var meetingID: String?
    public var taskID: TaskID?
    public var options = RoutineOptions()
    /// Set while a failed run waits for its retry: the time the schedule would have run next, restored when the retry is claimed.
    public var retryNext: Date?
    public var retryAttempt = 0
    /// Set when the routine is defined by a file on the Mac. Its definition comes from that file, so only the file changes it.
    public var file: RoutineFileRef?

    public func timeZone(system: TimeZone) -> TimeZone { zone.flatMap(TimeZone.init(identifier:)) ?? system }
    public var isLive: Bool { status == .open || status == .snoozed }
    /// A prompt that continues the task that set it, instead of starting a new one.
    public var isFollowUp: Bool { action == .prompt && taskID != nil }
    public var repeats: Bool { schedule.repeats }

    /// Live and asking for attention: a reminder surfaced and not yet finished, or anything whose time has come.
    public func isDue(at now: Date) -> Bool {
        isLive && ((action == .remind && notifiedAt != nil) || (enabled && (nextAt ?? .distantFuture) <= now))
    }

    /// The time a due or upcoming item is about: when a surfaced reminder came up, else its next time.
    public var dueAt: Date? { notifiedAt ?? nextAt }
}

extension Notification.Name {
    /// A routine or wait was added, switched on or made due, so the scheduler's next wake may need to come sooner.
    public static let rickScheduleChanged = Notification.Name("RickScheduleChanged")
    /// A routine was surfaced, finished, snoozed, dismissed or removed, so a list on screen and a pill showing it may need to change.
    public static let rickRoutinesChanged = Notification.Name("RickRoutinesChanged")
    /// A routine was deleted by iCloud while tasks of its runs were still going. `userInfo["tasks"]` holds their ids ([String]), for the Mac to stop.
    public static let rickRoutineTasksOrphaned = Notification.Name("RickRoutineTasksOrphaned")
}

extension NotificationCenter {
    public func announceScheduleChange() { post(name: .rickScheduleChanged, object: nil) }
}

/// Everything Rick does or says at a set time, and the record of every run: routines that run a prompt, reminders, timers and follow-ups are all rows here, told apart by `Routine.action`.
/// A slot, one scheduled instant of one routine, is claimed by inserting its run row, and that row is unique, so no clock change, restart or race can start the same slot twice.
public actor RoutineStore {
    /// Live prompt routines that start a task of their own. Reminders and follow-ups are bounded by `maxActive` only.
    public static let maxRoutines = 100
    public static let maxActive = 2_000
    /// Once routines that finished or were dismissed, newest kept, so a long life of reminders does not grow the table.
    public static let keptEndedLimit = 500
    public static let keptRunLimit = 50
    public static let maxTitle = 200, maxWhy = 500, maxName = 80
    /// Starts the label of every follow-up in the progress of the task it parks.
    public static let followUpLabel = "your follow-up: "

    /// Which part of the list a page reads. `due` and `upcoming` split live routines at `now`; `finished` is once routines that are done or dismissed.
    public enum Scope: Sendable { case due, upcoming, finished }

    private let writer: any DatabaseWriter
    private var fileTrash: (@Sendable (_ id: String, _ path: String) async throws -> Void)?
    private static let active = "('queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused')"
    private static let live = "r.status IN ('open', 'snoozed')"
    private static let followsZoneRows = "enabled = 1 AND status = 'open' AND zone IS NULL AND repeating = 1 AND CASE WHEN json_valid(schedule_json) THEN json_extract(schedule_json, '$.every') IS NULL ELSE 1 END"
    /// The ids of rows that may be due, as two index ranges, so the exact test below runs on those and not on every live row.
    private static let dueCandidates = "SELECT id FROM routines WHERE enabled = 1 AND next_at <= :now UNION ALL SELECT id FROM routines WHERE notified_at IS NOT NULL AND status IN ('open', 'snoozed')"
    private static let dueRows = "(r.id IN (\(dueCandidates)) AND ((r.action = 'remind' AND r.notified_at IS NOT NULL) OR (r.enabled = 1 AND r.next_at <= :now)))"
    private static let isDue = "COALESCE(\(dueRows), 0)"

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

    /// `repeating` is virtual, so a once routine's schedule is read once per write, not once per tick. The index holds only the routines `rezone` can move: an interval counts elapsed time and has no clock time to move, and a schedule that is not JSON is left to be moved as before.
    /// A schedule that is not JSON counts as repeating, so one corrupt row cannot fail the migration or a write.
    static func indexZoneFollowers(in db: Database) throws {
        try db.execute(sql: "ALTER TABLE routines ADD COLUMN repeating INTEGER GENERATED ALWAYS AS (CASE WHEN json_valid(schedule_json) THEN json_extract(schedule_json, '$.once') IS NULL ELSE 1 END) VIRTUAL")
        try db.execute(sql: "CREATE INDEX routines_following_zone ON routines (computed_zone) WHERE \(followsZoneRows)")
    }

    /// Set while a due routine waits for the network, so a relaunch before it runs neither skips it as missed nor blames Rick being off. Cleared when its slot is claimed.
    static func addHeldOffline(in db: Database) throws {
        try db.execute(sql: "ALTER TABLE routines ADD COLUMN held_offline INTEGER NOT NULL DEFAULT 0")
    }

    /// Per-routine run options, the retry state, and what a run records about itself. Existing routines default to `needsMac`, and their runs to read.
    static func addRunOptions(in db: Database) throws {
        for (name, definition) in [("options_json", "TEXT NOT NULL DEFAULT '{}'"), ("retry_next", "DATETIME"), ("retry_attempt", "INTEGER NOT NULL DEFAULT 0"), ("grants_hash", "TEXT")] {
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN \(name) \(definition)")
        }
        for (name, definition) in [("summary", "TEXT"), ("read", "INTEGER NOT NULL DEFAULT 1"), ("skip", "TEXT"), ("device", "TEXT"), ("verdict", "TEXT"), ("attempt", "INTEGER NOT NULL DEFAULT 0"), ("trigger_key", "TEXT")] {
            try db.execute(sql: "ALTER TABLE routine_runs ADD COLUMN \(name) \(definition)")
        }
        // The phone lists unread results; the partial index keeps that a seek however long the history.
        try db.execute(sql: "CREATE INDEX routine_runs_unread ON routine_runs (routine_id) WHERE read = 0 AND summary IS NOT NULL")
        try db.execute(sql: "CREATE UNIQUE INDEX routine_runs_trigger ON routine_runs (routine_id, trigger_key) WHERE trigger_key IS NOT NULL")
        try db.execute(sql: "UPDATE routines SET grants_hash = NULL")
    }

    /// The file a routine is defined by and what the phone proposes for it, as columns of the row, and the local tables for a pinned approval, a run of steps that waits for an answer, and when each heartbeat task last ran. None of the tables syncs.
    static func addFileColumns(in db: Database) throws {
        for (name, definition) in [("file_path", "TEXT"), ("file_hash", "TEXT"), ("file_text", "TEXT"), ("file_summary", "TEXT"), ("proposed_text", "TEXT"), ("proposed_base", "TEXT"),
                                   ("proposed_at", "DATETIME"), ("proposed_handled_at", "DATETIME"), ("proposal_error", "TEXT")] {
            try db.execute(sql: "ALTER TABLE routines ADD COLUMN \(name) \(definition)")
        }
        try db.execute(sql: "CREATE UNIQUE INDEX routines_file_path ON routines (file_path) WHERE file_path IS NOT NULL")
        try db.execute(sql: "ALTER TABLE routine_runs ADD COLUMN file_hash TEXT")
        try db.execute(sql: """
            CREATE TABLE routine_approvals (
                routine_id TEXT PRIMARY KEY REFERENCES routines(id) ON DELETE CASCADE,
                file_hash TEXT NOT NULL,
                commands_json TEXT NOT NULL,
                allow_json TEXT NOT NULL,
                ceiling TEXT NOT NULL,
                approved_at DATETIME NOT NULL,
                surface TEXT NOT NULL
            )
            """)
        try db.execute(sql: """
            CREATE TABLE routine_step_runs (
                run_id INTEGER PRIMARY KEY REFERENCES routine_runs(id) ON DELETE CASCADE,
                routine_id TEXT NOT NULL,
                task_id TEXT NOT NULL,
                file_hash TEXT NOT NULL,
                state TEXT NOT NULL,
                cursor INTEGER NOT NULL DEFAULT 0,
                outputs_json TEXT NOT NULL,
                awaiting_step TEXT,
                token TEXT UNIQUE,
                expires_at DATETIME,
                updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX routine_step_runs_awaiting ON routine_step_runs (expires_at) WHERE state = 'awaiting'")
        try db.execute(sql: "CREATE TABLE heartbeat_tasks (name TEXT PRIMARY KEY, last_run_at DATETIME NOT NULL) WITHOUT ROWID")
    }

    /// Whether an id was made for a routine of Rick's own, as against an Apple Reminders identifier. Reminders and follow-ups made before routines took them in keep their `rm_` and `w_` ids.
    public static func owns(_ id: String) -> Bool { ["r_", "rm_", "w_"].contains { id.hasPrefix($0) } }

    // MARK: editing

    /// Throws what `add` would throw about the draft itself, so a person is never asked to approve one that cannot be stored.
    /// `checkTime` is false when an edit leaves a once routine at the time it already had, which may be past.
    public static func validate(_ draft: RoutineDraft, now: Date = .now, checkTime: Bool = true) throws {
        let remind = draft.action == .remind
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines), prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if remind {
            guard !name.isEmpty, name.fits(characters: maxTitle), !name.contains(where: \.isNewline) else { throw RoutineError(String(localized: "A reminder takes 1 to \(maxTitle) characters on one line.", bundle: .module, comment: "Reminder editor error shown in Settings")) }
        } else {
            guard !name.isEmpty, name.fits(characters: maxName), !name.contains(where: \.isNewline) else { throw RoutineError(String(localized: "A routine name takes 1 to 80 characters on one line.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            guard !prompt.isEmpty, prompt.fits(characters: RickLimits.Goal.maxCharacters) else { throw RoutineError(String(localized: "A routine prompt takes 1 to \(RickLimits.Goal.maxCharacters.formatted()) characters.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        }
        try draft.schedule.validate()
        if !remind, draft.taskID != nil, draft.schedule.repeats { throw RoutineError("A follow-up happens once.") }
        if let zone = draft.zone, TimeZone(identifier: zone) == nil { throw RoutineError(String(localized: "\(zone) is not a time zone name such as Europe/Berlin.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        if checkTime, case .once(let date) = draft.schedule, date <= now { throw RoutineError(String(localized: "That time has already passed.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        switch draft.check {
        case .fileChanged(let path)?: if !path.hasPrefix("/") || path.count > 1024 { throw RoutineError(String(localized: "A watched file needs an absolute path.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        case .calendarChanged(let hours)?: if !(1...RoutineCheck.maxLookAhead).contains(hours) { throw RoutineError(String(localized: "A calendar look-ahead takes 1 to \(RoutineCheck.maxLookAhead) hours.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        case .mailChanged(let query)?, .messagesChanged(let query)?: if (query?.count ?? 0) > RoutineCheck.maxQuery { throw RoutineError(String(localized: "A watched search takes up to \(RoutineCheck.maxQuery) characters.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        case .calendarLead(let minutes, let query)?:
            if !(1...RoutineCheck.maxLead).contains(minutes) { throw RoutineError(String(localized: "A calendar lead time takes 1 to \(RoutineCheck.maxLead) minutes.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            if (query?.count ?? 0) > RoutineCheck.maxQuery { throw RoutineError(String(localized: "A watched search takes up to \(RoutineCheck.maxQuery) characters.", bundle: .module, comment: "Routine editor error shown in Settings")) }
        case .taskFinished?, nil: break
        }
        if !remind { try draft.options.validate() }
    }

    /// A reminder's reason is clipped, not refused, so a long quote never keeps a reminder from being set.
    private static func fields(_ draft: RoutineDraft) -> (name: String, prompt: String) {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines), prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, draft.action == .remind ? prompt.clipped(characters: maxWhy) : prompt)
    }

    public func add(_ draft: RoutineDraft, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws -> Routine {
        try Self.validate(draft, now: now)
        let (name, prompt) = Self.fields(draft)
        let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? system
        let schedule = String(decoding: try Self.encoder.encode(draft.schedule), as: UTF8.self)
        let check = try draft.check.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }
        let options = String(decoding: try Self.encoder.encode(draft.options), as: UTF8.self)
        let added = try await writer.shieldedWrite { db in
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines WHERE status IN ('open', 'snoozed')")! < Self.maxActive else { throw RoutineError("Rick keeps at most \(Self.maxActive) open reminders and routines. Finish or delete some first.") }
            if draft.action == .prompt, draft.taskID == nil {
                guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines WHERE status IN ('open', 'snoozed') AND action = 'prompt' AND task_id IS NULL")! < Self.maxRoutines else { throw RoutineError("Rick keeps at most \(Self.maxRoutines) routines. Remove one first.") }
            }
            let id = "r_" + UUID().uuidString.prefix(8).lowercased()
            try db.execute(sql: """
                INSERT INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, check_json, check_state, enabled, next_at, created_at, updated_at, action, status, timer, chat_id, meeting_id, task_id, options_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, 'open', ?, ?, ?, ?, ?)
                """, arguments: [id, name, prompt, schedule, draft.zone, draft.zone == nil ? system.identifier : nil, draft.missed.rawValue, check, draft.check?.fingerprint(),
                                 draft.schedule.next(after: now, in: zone), now, now, draft.action.rawValue, draft.timer && draft.action == .remind, draft.chatID, draft.meetingID, draft.taskID, options])
            return try Self.fetch(db, id: id)!
        }
        announce()
        return added
    }

    /// Replaces a routine's name, prompt, schedule, zone, missed policy, action, check and run options, and switches it on or off when `enabled` is given. Throws what `add` would throw about the draft.
    /// The next time moves only when the schedule, the zone or the on switch changed, so renaming a routine that is about to run does not push it back. A new time brings a finished once routine back.
    /// A changed check starts from a fresh baseline. A changed prompt ends what the routine was allowed to do, since those grants were given for the old words.
    public func update(_ id: String, _ draft: RoutineDraft, enabled: Bool? = nil, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws -> Routine {
        let (name, prompt) = Self.fields(draft)
        let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? system
        let schedule = String(decoding: try Self.encoder.encode(draft.schedule), as: UTF8.self)
        let check = try draft.check.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }
        let options = String(decoding: try Self.encoder.encode(draft.options), as: UTF8.self)
        let updated = try await writer.shieldedWrite { db in
            guard let old = try Self.fetch(db, id: id) else { throw RoutineError("No routine \(id).") }
            if old.file != nil { throw RoutineError(String(localized: "This routine is defined by its file.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            try Self.validate(draft, now: now, checkTime: draft.schedule != old.schedule)
            let on = enabled ?? old.enabled
            let moved = draft.schedule != old.schedule || draft.zone != old.zone || on != old.enabled
            let next = on ? (moved ? draft.schedule.next(after: now, in: zone) : old.nextAt) : nil
            try db.execute(sql: """
                UPDATE routines SET name = ?, prompt = ?, schedule_json = ?, zone = ?, computed_zone = ?, missed = ?, check_json = ?, action = ?, options_json = ?,
                    check_state = CASE WHEN ? THEN check_state ELSE ? END, enabled = ?, next_at = ?, updated_at = ?,
                    status = CASE WHEN ? AND ? IS NOT NULL THEN 'open' ELSE status END, completed_at = CASE WHEN ? AND ? IS NOT NULL THEN NULL ELSE completed_at END,
                    notified_at = CASE WHEN ? THEN NULL ELSE notified_at END,
                    retry_attempt = CASE WHEN ? THEN 0 ELSE retry_attempt END, retry_next = CASE WHEN ? THEN NULL ELSE retry_next END,
                    grants_json = CASE WHEN prompt <> ? THEN '[]' ELSE grants_json END, grants_hash = CASE WHEN prompt <> ? THEN NULL ELSE grants_hash END WHERE id = ?
                """, arguments: [name, prompt, schedule, draft.zone, draft.zone == nil ? system.identifier : nil, draft.missed.rawValue, check, draft.action.rawValue, options,
                                 draft.check == old.check, draft.check?.fingerprint(), on, next, now, moved, next, moved, next, moved, moved, moved, prompt, prompt, id])
            return try Self.fetch(db, id: id)!
        }
        announce()
        return updated
    }

    public func setEnabled(_ id: String, _ enabled: Bool, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws {
        try await writer.shieldedWrite { db in
            guard let routine = try Self.fetch(db, id: id) else { throw RoutineError("No routine \(id).") }
            if enabled, routine.file?.summary.isBroken == true { throw RoutineError(String(localized: "This routine's file has errors. Fix it first.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            let next = enabled ? routine.schedule.next(after: now, in: routine.timeZone(system: system)) : nil
            if enabled, !routine.isLive || next == nil { throw RoutineError(String(localized: "That time has passed. Remove the routine and add a new one.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            try db.execute(sql: "UPDATE routines SET enabled = ?, next_at = ?, computed_zone = ?, updated_at = ? WHERE id = ?",
                           arguments: [enabled, next, routine.zone == nil ? system.identifier : nil, now, id])
        }
        announce()
    }

    /// Deletes a routine with its runs. A run still going loses its record with it, so `delegate` stops those tasks. Without one they are left running and the log says so.
    public func remove(_ id: String, stopping delegate: (any TaskDelegating)? = nil) async throws {
        try await remove(id, stopping: delegate.map { delegate in { @Sendable task in try await delegate.stop(task) } })
    }

    /// A routine defined by a file is removed by moving the file to the trash folder, through the hook the Mac's `RoutineFiles` sets, so a removal can be taken back. Where there is no hook, as on the phone, it is refused.
    public func remove(_ id: String, stopping stop: (@Sendable (TaskID) async throws -> Void)?) async throws {
        if let path = try await writer.shieldedRead({ db in try String.fetchOne(db, sql: "SELECT file_path FROM routines WHERE id = ?", arguments: [id]) }) {
            guard let trash = fileTrash else { throw RoutineError(String(localized: "Ask Rick to remove it.", bundle: .module, comment: "Shown when a routine defined by a file is removed from a device that has no files")) }
            try await trash(id, path)
        }
        try await delete(id, stopping: stop)
    }

    func useFileTrash(_ trash: (@Sendable (_ id: String, _ path: String) async throws -> Void)?) { fileTrash = trash }

    /// The row and its runs, with nothing done to a file.
    func delete(_ id: String, stopping stop: (@Sendable (TaskID) async throws -> Void)?) async throws {
        let live = try await writer.shieldedWrite { db -> [TaskID] in
            let live = try String.fetchAll(db, sql: "SELECT u.task_id FROM routine_runs u JOIN tasks t ON t.id = u.task_id WHERE u.routine_id = ? AND t.status IN \(Self.active)", arguments: [id])
            try db.execute(sql: "DELETE FROM routines WHERE id = ?", arguments: [id])
            guard db.changesCount == 1 else { throw RoutineError("No routine \(id).") }
            return live
        }
        announce()
        for task in live {
            guard let stop else { RickLog.error("Routine \(id) was removed while its task \(task) is still running, and nothing was given to stop it."); continue }
            do { try await stop(task) } catch { RickLog.error("Could not stop task \(task) of removed routine \(id): \(error.localizedDescription)") }
        }
    }

    /// Ends a live routine as done, or for a repeating reminder finishes what it surfaced: it keeps its schedule. One that has not come up yet skips that time instead.
    /// Returns the routine as it is now, nil when there is none.
    @discardableResult
    public func complete(_ id: String, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws -> Routine? {
        let result = try await writer.shieldedWrite { db -> Routine? in
            guard let routine = try Self.fetch(db, id: id), routine.isLive else { return try Self.fetch(db, id: id) }
            if routine.repeats {
                let next = routine.notifiedAt == nil ? routine.nextAt.flatMap { routine.schedule.next(after: max(now, $0), slot: $0, in: routine.timeZone(system: system)) } ?? routine.nextAt : routine.nextAt
                try db.execute(sql: "UPDATE routines SET next_at = ?, status = 'open', notified_at = NULL, completed_at = ?, updated_at = ? WHERE id = ?", arguments: [next, now, now, id])
            } else {
                try db.execute(sql: "UPDATE routines SET status = 'done', next_at = NULL, completed_at = ?, updated_at = ? WHERE id = ?", arguments: [now, now, id])
                try Self.prune(db)
            }
            return try Self.fetch(db, id: id)
        }
        announce()
        return result
    }

    /// Puts a live routine off until `until`, and it comes up again then.
    public func snooze(_ id: String, until: Date, now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routines SET next_at = ?, status = 'snoozed', enabled = 1, notified_at = NULL, updated_at = ? WHERE id = ? AND status IN ('open', 'snoozed')", arguments: [until, now, id])
            guard db.changesCount == 1 else { throw RoutineError("No open routine \(id).") }
        }
        announce()
    }

    /// Cancels a live routine without doing it, keeping it in the done list. Returns the routine, nil when none was live.
    @discardableResult
    public func dismiss(_ id: String, now: Date = .now) async throws -> Routine? {
        let result = try await writer.shieldedWrite { db -> Routine? in
            try db.execute(sql: "UPDATE routines SET status = 'dismissed', next_at = NULL, completed_at = ?, updated_at = ? WHERE id = ? AND status IN ('open', 'snoozed')", arguments: [now, now, id])
            guard db.changesCount == 1 else { return nil }
            try Self.prune(db)
            return try Self.fetch(db, id: id)
        }
        announce()
        return result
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
            var grants = routine.grants.filter { $0.isLive(at: now) && !Self.isStale($0, at: now) }
            change(&grants)
            try db.execute(sql: "UPDATE routines SET grants_json = ?, grants_hash = ? WHERE id = ?", arguments: [String(decoding: try Self.encoder.encode(grants), as: UTF8.self), PromptHash.of(routine.prompt), id])
        }
        NotificationCenter.default.announceScheduleChange()
    }

    /// Runs a prompt routine now as a task the person is here for, so what it needs approval for asks them. It always runs, whether or not its check would find a change and whether or not it is switched on,
    /// and is recorded among its runs. Throws when the routine is not one that runs a prompt, or its last run is still going, which a second run would overlap. `brief` is what the task is told, the routine's prompt as it runs at its time.
    public func startNow(_ id: String, via delegate: any TaskDelegating, from: TaskID? = nil, now: Date = .now) async throws -> BackgroundSummary {
        let (routine, run) = try await writer.shieldedWrite { db -> (Routine, Int64) in
            guard let routine = try Self.fetch(db, id: id), routine.isLive else { throw RoutineError("No routine \(id).") }
            guard routine.action == .prompt, !routine.isFollowUp else { throw RoutineError("Only a routine that does something each time can run now.") }
            if routine.file?.summary.isBroken == true { throw RoutineError(String(localized: "This routine's file has errors. Fix it first.", bundle: .module, comment: "Routine editor error shown in Settings")) }
            guard try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routine_runs u JOIN tasks t ON t.id = u.task_id WHERE u.routine_id = ? AND t.status IN \(Self.active))", arguments: [id])! else {
                throw RoutineError(String(localized: "\(routine.name) is still running from its last run.", bundle: .module, comment: "Shown when a routine is asked to run while its previous run is going"))
            }
            try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note) VALUES (?, ?, ?, 'ran', ?)", arguments: [id, now, now, "Run now."])
            let run = db.lastInsertedRowID
            try Self.pruneRuns(db, of: id)
            return (routine, run)
        }
        NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil)
        do {
            let started = try await delegate.start(routine: id, brief: routine.prompt, from: from)
            try await attach(run, task: started.id)
            return started
        } catch {
            do { try await attach(run, task: nil, failure: "Could not start: \(error.localizedDescription)") } catch { RickLog.error("Could not record that routine \(id) did not start: \(error.localizedDescription)") }
            throw error
        }
    }

    /// Makes an enabled routine due now. It runs at the next scheduler tick, through the rules of any other run, so a check that finds nothing new still skips it. A person's own Run now uses `startNow`.
    public func runNow(_ id: String, now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routines SET next_at = ?, updated_at = ? WHERE id = ? AND enabled = 1 AND status IN ('open', 'snoozed')", arguments: [now, now, id])
            guard db.changesCount == 1 else { throw RoutineError("No enabled routine \(id).") }
        }
        NotificationCenter.default.announceScheduleChange()
    }

    /// Asks for a run from a device that is not the one that runs it: writes `run_requested_at`, which syncs, and the Mac that owns the routine starts it (`PhoneService.handleRunRequest`).
    /// The request is made now and answered by whoever claims it, so a second tap before then only moves the mark. Throws when no live routine has this id.
    public func requestRun(_ id: String, now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routines SET run_requested_at = ? WHERE id = ? AND status IN ('open', 'snoozed') AND action = 'prompt'", arguments: [now, id])
            guard db.changesCount == 1 else { throw RoutineError("No routine \(id) that can run.") }
        }
        NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil)
    }

    // MARK: results

    public static let summaryLimit = 2_000
    /// A grant given to a routine lapses after this, so a routine nobody has looked at for three months asks again.
    static let grantLifetime: TimeInterval = 90 * 86_400

    static func isStale(_ grant: ApprovalGrant, at now: Date) -> Bool {
        if case .thisRoutine = grant.lifetime { return now.timeIntervalSince(grant.createdAt) > grantLifetime }
        return false
    }

    /// Records what a routine run ended with: its result in a few lines and the verdict the model gave. Returns the run, nil when `task` is not a routine's. O(log n) on `routine_runs_task`.
    @discardableResult
    public func finish(task: TaskID, summary: String, verdict: RunVerdict?, blocked: Bool = false, now: Date = .now) async throws -> RoutineRun? {
        let run = try await writer.shieldedWrite { db -> RoutineRun? in
            let text = String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.summaryLimit))
            try db.execute(sql: "UPDATE routine_runs SET summary = ?, verdict = ?, read = 0, skip = CASE WHEN ? THEN 'blocked' ELSE skip END WHERE task_id = ?", arguments: [text.isEmpty ? "No report." : text, verdict?.rawValue, blocked, task])
            guard db.changesCount == 1 else { return nil }
            return try Row.fetchOne(db, sql: Self.runSelect + " WHERE u.task_id = ?", arguments: [task]).map(Self.run)
        }
        if run != nil { NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil) }
        return run
    }

    /// Whether the person is told that `task` ended, by its routine's notify policy and the verdict its run ended with. A run already marked read, as a silent one is, tells no one. True for a task that is not a routine run. O(log n) on `routine_runs_task`.
    public func shouldNotify(task: TaskID) async throws -> Bool {
        try await writer.shieldedRead { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT r.options_json AS options, u.verdict AS verdict, u.read AS seen FROM routine_runs u JOIN routines r ON r.id = u.routine_id WHERE u.task_id = ?", arguments: [task]) else { return true }
            if (row["seen"] as Bool? ?? false) { return false }
            let options = (try? Self.decoder.decode(RoutineOptions.self, from: Data((row["options"] as String? ?? "{}").utf8))) ?? RoutineOptions()
            return options.notifies(verdict: (row["verdict"] as String?).flatMap(RunVerdict.init))
        }
    }

    /// Marks one run's result, or every result of a routine, as seen. Synced, so the other devices clear it too.
    public func markRead(routine id: String, run: Int64? = nil) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_runs SET read = 1 WHERE routine_id = ? AND read = 0 AND summary IS NOT NULL AND (? IS NULL OR id = ?)", arguments: [id, run, run])
        }
        NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil)
    }

    /// Marks the result of the run that `task` was, as seen. For a result read as a task and not in its routine's history.
    public func markRead(task: TaskID) async throws {
        let changed = try await writer.shieldedWrite { db -> Bool in
            try db.execute(sql: "UPDATE routine_runs SET read = 1 WHERE task_id = ? AND read = 0 AND summary IS NOT NULL", arguments: [task])
            return db.changesCount > 0
        }
        if changed { NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil) }
    }

    /// How many results nobody has seen, as `RoutineRun.isUnread` counts them, for a badge. O(unread) on `routine_runs_unread`.
    public func unreadCount() async throws -> Int {
        try await writer.shieldedRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routine_runs WHERE read = 0 AND summary IS NOT NULL AND kind = 'ran'")! }
    }

    /// Results nobody has seen, newest first, at most `limit`. O(log n + limit) on `routine_runs_unread`.
    public func unread(limit: Int = 50) async throws -> [RoutineRun] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: Self.runSelect + " WHERE u.read = 0 AND u.summary IS NOT NULL ORDER BY u.id DESC LIMIT ?", arguments: [max(limit, 0)]).compactMap { try? Self.run($0) }
        }
    }

    /// Whether the run that just failed gets another try: it has retries left, and the schedule's own next time is not already sooner. The retry is the routine's next slot, and
    /// the time the schedule would have run next comes back when it is claimed. Returns the time it will run, nil when none was set up. A retried once routine is open again until it runs.
    @discardableResult
    public func scheduleRetry(task: TaskID, now: Date = .now) async throws -> Date? {
        let at = try await writer.shieldedWrite { db -> Date? in
            guard let row = try Row.fetchOne(db, sql: "SELECT u.attempt AS attempt, r.id AS id FROM routine_runs u JOIN routines r ON r.id = u.routine_id WHERE u.task_id = ? AND r.enabled = 1", arguments: [task]),
                  let routine = try Self.fetch(db, id: row["id"]), routine.action == .prompt, !routine.isFollowUp else { return nil }
            let attempt: Int = row["attempt"]
            guard attempt < routine.options.retries else { return nil }
            let at = now.addingTimeInterval(routine.options.backoff(attempt: attempt + 1))
            if let next = routine.nextAt, routine.status != .done, next <= at { return nil }
            try db.execute(sql: "UPDATE routines SET retry_next = next_at, retry_attempt = ?, next_at = ?, status = 'open', completed_at = NULL, updated_at = ? WHERE id = ?", arguments: [attempt + 1, at, now, routine.id])
            return at
        }
        if at != nil { announce() }
        return at
    }

    // MARK: reading

    /// Live routines, oldest first, at most `maxActive`. `promptsOnly` leaves out reminders, timers and follow-ups, which are not routines a person sets up to run.
    public func list(promptsOnly: Bool = false) async throws -> [Routine] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: Self.select + " WHERE \(Self.live)" + (promptsOnly ? " AND r.action = 'prompt' AND r.task_id IS NULL" : "") + " ORDER BY r.created_at, r.id LIMIT ?", arguments: [Self.maxActive]).compactMap(Self.readable)
        }
    }

    /// Live routines by next time, soonest first, those with no next time last. At most `limit` rows. O(log n + limit) on `routines_live`.
    public func soonest(limit: Int) async throws -> [Routine] {
        try await writer.shieldedRead { db in try Self.byNextAt(db, where: Self.live, [:], limit: max(limit, 0), offset: 0).compactMap(Self.readable) }
    }

    /// Rows in `next_at` order, those without one last, read as two seeks so `routines_live` supplies the order and nothing is sorted.
    private static func byNextAt(_ db: Database, where clause: String, _ arguments: StatementArguments, limit: Int, offset: Int) throws -> [Row] {
        func read(nulls: Bool, limit: Int, offset: Int) throws -> [Row] {
            try Row.fetchAll(db, sql: select + " WHERE \(clause) AND r.next_at IS \(nulls ? "" : "NOT ")NULL ORDER BY \(nulls ? "" : "r.next_at, ")r.id LIMIT :limit OFFSET :offset", arguments: arguments + ["limit": limit, "offset": offset])
        }
        var rows = try read(nulls: false, limit: limit, offset: offset)
        guard rows.count < limit else { return rows }
        let timed = rows.isEmpty && offset > 0 ? try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines r WHERE \(clause) AND r.next_at IS NOT NULL", arguments: arguments)! : offset + rows.count
        rows += try read(nulls: true, limit: limit - rows.count, offset: max(offset - timed, 0))
        return rows
    }

    /// A page of one scope: `due` soonest first, `upcoming` by next time with paused ones last, `finished` newest first.
    /// O(log n + due) for `due` and O(log n + offset + limit + due) for `upcoming`, on `routines_live`, `routines_awaiting` and `routines_ended`.
    public func page(_ scope: Scope, now: Date = .now, limit: Int = 50, offset: Int = 0) async throws -> [Routine] {
        let (limit, offset) = (max(limit, 0), max(offset, 0))
        return try await writer.shieldedRead { db in
            switch scope {
            case .due:
                try Row.fetchAll(db, sql: Self.select + " WHERE \(Self.live) AND \(Self.dueRows) ORDER BY COALESCE(r.notified_at, r.next_at), r.id LIMIT :limit OFFSET :offset", arguments: ["now": now, "limit": limit, "offset": offset]).compactMap(Self.readable)
            case .upcoming:
                try Self.byNextAt(db, where: "\(Self.live) AND NOT \(Self.isDue)", ["now": now], limit: limit, offset: offset).compactMap(Self.readable)
            case .finished:
                try Row.fetchAll(db, sql: Self.select + " WHERE r.status IN ('done', 'dismissed') ORDER BY r.completed_at DESC, r.id LIMIT :limit OFFSET :offset", arguments: ["limit": limit, "offset": offset]).compactMap(Self.readable)
            }
        }
    }

    /// How many routines each scope holds, for badges and empty states. O(due log n) for `due`, and index-only counts of the live and finished entries, at most `maxActive` + `keptEndedLimit`.
    public func counts(now: Date = .now) async throws -> (due: Int, upcoming: Int, finished: Int) {
        try await writer.shieldedRead { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM routines r WHERE \(Self.live) AND \(Self.dueRows)) AS due,
                       (SELECT COUNT(*) FROM routines r WHERE \(Self.live)) AS live,
                       (SELECT COUNT(*) FROM routines r WHERE r.status IN ('done', 'dismissed')) AS finished
                """, arguments: ["now": now])!
            let (due, live): (Int, Int) = (row["due"], row["live"])
            return (due, live - due, row["finished"])
        }
    }

    /// The routine a task was started for. O(log n) on `routine_runs_task`.
    public func routineID(of task: TaskID) async throws -> String? {
        try await writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT routine_id FROM routine_runs WHERE task_id = ?", arguments: [task]) }
    }

    /// When each live follow-up of `task` fires, nil for one switched off. O(routines), which `maxActive` bounds.
    public func followUpTimes(of task: TaskID) async throws -> [Date?] {
        try await writer.shieldedRead { db in try Date?.fetchAll(db, sql: "SELECT next_at FROM routines WHERE task_id = ? AND action = 'prompt' AND status IN ('open', 'snoozed')", arguments: [task]) }
    }

    public func routine(_ id: String) async throws -> Routine? { try await writer.shieldedRead { db in try Self.fetch(db, id: id) } }

    /// Newest first. O(log n + limit) on the routine's run rows.
    public func runs(of id: String, limit: Int = 20) async throws -> [RoutineRun] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: Self.runSelect + " WHERE u.routine_id = ? ORDER BY u.id DESC LIMIT ?", arguments: [id, max(limit, 0)]).compactMap { row in
            do { return try Self.run(row) } catch { RickLog.error("Skipped unreadable routine run \(row["id"] as Int64? ?? 0): \(error.localizedDescription)"); return nil }
        } }
    }

    /// Enabled routines that run a prompt and whose time has come, earliest first. O(log n + limit) on `routines_due`.
    public func due(now: Date, limit: Int = 20) async throws -> [Routine] {
        try await due(now: now, limit: limit, action: .prompt)
    }

    /// Enabled reminders whose time has come, earliest first. O(log n + limit) on `routines_due`.
    public func dueReminders(now: Date, limit: Int = 50) async throws -> [Routine] {
        try await due(now: now, limit: limit, action: .remind)
    }

    /// A due row that no longer decodes is disabled, so the scheduler stops meeting it every tick. Its data stays for inspection.
    private func due(now: Date, limit: Int, action: RoutineAction) async throws -> [Routine] {
        let (routines, unreadable) = try await writer.shieldedRead { db -> ([Routine], [String]) in
            var routines: [Routine] = [], unreadable: [String] = []
            for row in try Row.fetchAll(db, sql: Self.select + " WHERE r.enabled = 1 AND r.next_at <= ? AND r.action = ? ORDER BY r.next_at LIMIT ?", arguments: [now, action.rawValue, limit]) {
                if let routine = Self.readable(row) { routines.append(routine) } else if let id = row["id"] as String? { unreadable.append(id) }
            }
            return (routines, unreadable)
        }
        if !unreadable.isEmpty {
            try await writer.shieldedWrite { db in
                try db.execute(sql: "UPDATE routines SET enabled = 0, updated_at = ? WHERE enabled = 1 AND id IN (\(databaseQuestionMarks(count: unreadable.count)))", arguments: StatementArguments([now]) + StatementArguments(unreadable))
            }
            RickLog.error("Disabled \(unreadable.count) unreadable routine(s): \(unreadable.joined(separator: ", "))")
        }
        return routines
    }

    /// When the earliest enabled prompt routine that needs this Mac comes due after `now`, nil when none does. One that may run anywhere does not wake the Mac, since an iPhone can run it, and one already due needs no wake. The heartbeat is left out: the scheduler wakes the Mac for it only at a slot where a task is due. O(k) on `routines_due`, stopping at the first match.
    public func nextWake(after now: Date) async throws -> Date? {
        try await writer.shieldedRead { db in
            try Date.fetchOne(db, sql: """
                SELECT MIN(next_at) FROM routines WHERE enabled = 1 AND next_at > ? AND action = 'prompt' AND task_id IS NULL AND COALESCE(json_extract(options_json, '$.location'), 'needsMac') <> 'anyDevice'
                    AND COALESCE(json_extract(options_json, '$.wake'), 1) <> 0 AND id <> ?
                """, arguments: [now, RoutineFiles.heartbeatID])
        }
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

    /// Marks a due routine as waiting for the network; see `addHeldOffline`.
    public func holdOffline(_ id: String) async throws {
        try await writer.shieldedWrite { db in try db.execute(sql: "UPDATE routines SET held_offline = 1 WHERE id = ?", arguments: [id]) }
    }

    public func isHeldOffline(_ id: String) async throws -> Bool {
        try await writer.shieldedRead { db in try Bool.fetchOne(db, sql: "SELECT held_offline FROM routines WHERE id = ?", arguments: [id]) ?? false }
    }

    public func checkState(_ id: String) async throws -> String? {
        try await writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT check_state FROM routines WHERE id = ?", arguments: [id]) }
    }

    // MARK: scheduling

    /// Claims a slot: records its run and moves `next_at` on, in one transaction. Returns the run's id, or nil when the slot was already claimed,
    /// in which case only `next_at` moves. Also nil, with nothing changed, when the routine was edited, snoozed, switched off or removed since `slot` was read, so a stale firing never overwrites the person's change. `next` nil ends a once routine as done, except a reminder that was surfaced, which stays open until the person finishes it.
    /// `skip` says why a skipped slot did not run, `device` which device claimed it, and `triggerKey` makes the claim idempotent for an event: a second claim with the same key claims nothing.
    public func settle(_ id: String, slot: Date, next: Date?, kind: RoutineRun.Kind, note: String, skip: RunSkip? = nil, device: String? = nil, triggerKey: String? = nil, checkState: String? = nil, now: Date) async throws -> Int64? {
        let claimed = try await writer.shieldedWrite { db -> Int64? in
            // Dates are stored to the millisecond and can come back a millisecond off, so equal times are compared in code, not in SQL.
            guard let stored = try Date.fetchOne(db, sql: "SELECT next_at FROM routines WHERE id = ? AND enabled = 1 AND status IN ('open', 'snoozed')", arguments: [id]), abs(stored.timeIntervalSince(slot)) < 0.5 else { return nil }
            let attempt = try Int.fetchOne(db, sql: "SELECT retry_attempt FROM routines WHERE id = ?", arguments: [id]) ?? 0
            try db.execute(sql: "INSERT OR IGNORE INTO routine_runs (routine_id, slot_at, started_at, kind, note, skip, device, attempt, trigger_key, read) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1)",
                           arguments: [id, slot, now, kind.rawValue, note, skip?.rawValue, device, attempt, triggerKey])
            guard db.changesCount == 1 else {
                try db.execute(sql: "UPDATE routines SET next_at = ?, updated_at = ?, held_offline = 0, retry_next = NULL, retry_attempt = 0 WHERE id = ?", arguments: [next, now, id])
                return nil
            }
            let run = db.lastInsertedRowID
            try db.execute(sql: """
                UPDATE routines SET next_at = :next, check_state = COALESCE(:check, check_state), updated_at = :now, held_offline = 0, retry_next = NULL, retry_attempt = 0,
                    notified_at = CASE WHEN action = 'remind' AND :surfaced THEN :now ELSE notified_at END,
                    status = CASE WHEN action = 'remind' AND :surfaced THEN 'open' WHEN :ends THEN 'done' ELSE status END,
                    completed_at = CASE WHEN :ends AND NOT (action = 'remind' AND :surfaced) THEN :now ELSE completed_at END
                WHERE id = :id
                """, arguments: ["next": next, "check": checkState, "now": now, "surfaced": kind == .ran, "ends": next == nil, "id": id])
            try Self.pruneRuns(db, of: id)
            if next == nil { try Self.prune(db) }
            return run
        }
        if claimed != nil { NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil) }
        return claimed
    }

    /// Ties a claimed run to its task, or turns it into a skip when the task could not start. Throws when the run is gone, as when its routine was removed meanwhile.
    /// A once routine whose run never started is opened again to try later, up to `launchTries` times, so a failed start does not use up the only run it had.
    public func attach(_ run: Int64, task: TaskID?, failure: String? = nil, skip: RunSkip = .launchFailed, now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_runs SET task_id = ?, kind = ?, note = COALESCE(?, note), skip = CASE WHEN ? THEN ? ELSE skip END, read = CASE WHEN ? THEN 1 ELSE read END WHERE id = ?",
                           arguments: [task, failure == nil ? RoutineRun.Kind.ran.rawValue : RoutineRun.Kind.skipped.rawValue, failure, failure != nil, skip.rawValue, failure != nil, run])
            guard db.changesCount == 1 else { throw RoutineError("Run \(run) is gone, so it was not tied to its task.") }
            if failure != nil, skip == .launchFailed { try Self.reopenConsumedOnce(db, run: run, now: now) }
        }
    }

    /// Records which version of its file a run started from. Local: the column is not synced.
    public func stamp(run: Int64, fileHash: String) async throws {
        try await writer.shieldedWrite { db in try db.execute(sql: "UPDATE routine_runs SET file_hash = ? WHERE id = ?", arguments: [fileHash, run]) }
    }

    static let launchTries = 3

    private static func reopenConsumedOnce(_ db: Database, run: Int64, now: Date) throws {
        try db.execute(sql: """
            UPDATE routines SET status = 'open', enabled = 1, next_at = ?, completed_at = NULL, updated_at = ?
            WHERE id = (SELECT routine_id FROM routine_runs WHERE id = ?) AND action = 'prompt' AND status = 'done' AND repeating = 0
                AND (SELECT COUNT(*) FROM routine_runs u WHERE u.routine_id = routines.id AND u.skip = 'launchFailed') < ?
            """, arguments: [now.addingTimeInterval(60), now, run, launchTries])
    }

    /// After a backwards clock change, a routine's stored time may lie beyond its schedule's next time: pull it back. A slot that already ran is claimed
    /// and cannot run again. A snoozed routine keeps the time it was put off to. O(R).
    public func reanchor(now: Date, system: TimeZone) async throws {
        try await writer.shieldedWrite { db in
            for routine in try Row.fetchAll(db, sql: Self.select + " WHERE r.enabled = 1 AND r.status = 'open' AND r.next_at > ?", arguments: [now]).compactMap(Self.readable) {
                guard let stored = routine.nextAt, let expected = routine.schedule.next(after: now, slot: stored, in: routine.timeZone(system: system)), stored > expected else { continue }
                try db.execute(sql: "UPDATE routines SET next_at = ? WHERE id = ?", arguments: [expected, routine.id])
            }
        }
    }

    /// Open repeating routines that follow this Mac's zone get their next time from the new zone. Missed runs are not made up. A once routine names an instant, and a snoozed one keeps the time it was put off to.
    /// A tick with none to move is three seeks on `routines_following_zone` and takes no write lock; moving them is O(R log n) for the R that follow the zone.
    public func rezone(now: Date, system: TimeZone) async throws {
        let follows = "SELECT id FROM routines WHERE \(Self.followsZoneRows) AND computed_zone"
        let stale = "\(follows) IS NULL UNION ALL \(follows) < :zone UNION ALL \(follows) > :zone"
        let needed = try await writer.shieldedRead { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (\(stale))", arguments: ["zone": system.identifier])
        }
        guard needed == true else { return }
        try await writer.shieldedWrite { db in
            for routine in try Row.fetchAll(db, sql: Self.select + " WHERE r.id IN (\(stale))", arguments: ["zone": system.identifier]).compactMap(Self.readable) {
                try db.execute(sql: "UPDATE routines SET next_at = ?, computed_zone = ? WHERE id = ?", arguments: [routine.schedule.next(after: now, in: system), system.identifier, routine.id])
            }
        }
    }

    /// A prompt run claimed but never given a task lost its process before it began. It is marked skipped and not retried, so nothing can run twice.
    /// A follow-up whose task is gone or finished could not be continued, so it is dismissed. One that was claimed and whose task still waits with nothing else to wake it lost the wake-up when Rick quit,
    /// so it is opened again to fire at once, and the task continues.
    public func reconcile(now: Date = .now) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: """
                UPDATE routines SET status = 'open', enabled = 1, next_at = :now, completed_at = NULL, updated_at = :now
                WHERE action = 'prompt' AND task_id IS NOT NULL AND status = 'done'
                    AND EXISTS (SELECT 1 FROM routine_runs u WHERE u.routine_id = routines.id AND u.kind = 'ran' AND u.task_id = routines.task_id)
                    AND EXISTS (SELECT 1 FROM tasks t WHERE t.id = routines.task_id AND t.status = 'waiting')
                    AND NOT EXISTS (SELECT 1 FROM waits w WHERE w.task_id = routines.task_id AND w.state = 'pending')
                    AND NOT EXISTS (SELECT 1 FROM routines o WHERE o.task_id = routines.task_id AND o.action = 'prompt' AND o.status IN ('open', 'snoozed'))
                """, arguments: ["now": now])
            try db.execute(sql: """
                UPDATE routines SET status = 'open', enabled = 1, next_at = :now, completed_at = NULL, updated_at = :now
                WHERE action = 'prompt' AND status = 'done' AND repeating = 0 AND task_id IS NULL
                    AND EXISTS (SELECT 1 FROM routine_runs u WHERE u.routine_id = routines.id AND u.kind = 'ran' AND u.task_id IS NULL AND u.device IS NULL)
                """, arguments: ["now": now])
            try db.execute(sql: "UPDATE routine_runs SET kind = 'skipped', skip = 'interrupted', read = 1, note = 'Rick quit before this run started.' WHERE kind = 'ran' AND task_id IS NULL AND device IS NULL AND routine_id IN (SELECT id FROM routines WHERE action = 'prompt')")
            try db.execute(sql: """
                UPDATE routines SET status = 'dismissed', next_at = NULL, completed_at = ?, updated_at = ?
                WHERE action = 'prompt' AND task_id IS NOT NULL AND status IN ('open', 'snoozed')
                    AND NOT EXISTS (SELECT 1 FROM tasks t WHERE t.id = routines.task_id AND t.status IN \(Self.active))
                """, arguments: [now, now])
            try Self.prune(db)
        }
    }

    // MARK: rows

    private static func pruneRuns(_ db: Database, of id: String) throws {
        try db.execute(sql: "DELETE FROM routine_runs WHERE routine_id = ? AND id <= COALESCE((SELECT id FROM routine_runs WHERE routine_id = ? ORDER BY id DESC LIMIT 1 OFFSET ?), 0)", arguments: [id, id, keptRunLimit])
    }

    /// Keeps the newest `keptEndedLimit` finished once routines. Their runs go with them.
    private static func prune(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM routines WHERE status IN ('done', 'dismissed') AND rowid NOT IN (SELECT rowid FROM routines WHERE status IN ('done', 'dismissed') ORDER BY completed_at DESC, rowid DESC LIMIT ?)", arguments: [keptEndedLimit])
    }

    private nonisolated func announce() { NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil); NotificationCenter.default.announceScheduleChange() }

    static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = .sortedKeys; return encoder }()
    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()

    /// The first line of a task report that starts with `BlockedRun.lead`, read from the task itself so a run that ended before it was attached to its task is still seen.
    private static let blocked = "CASE WHEN t.report LIKE '\(BlockedRun.lead)%' THEN substr(t.report, 1, instr(t.report || char(10), char(10)) - 1) END AS task_blocked"
    private static let runSelect = "SELECT u.*, t.status AS task_status, t.outcome AS task_outcome, \(blocked) FROM routine_runs u LEFT JOIN tasks t ON t.id = u.task_id"
    private static let select = """
        SELECT r.*, u.id AS run_id, u.slot_at, u.started_at, u.kind, u.note, u.task_id AS run_task_id, u.summary AS run_summary, u.read AS run_read, u.skip AS run_skip,
               u.device AS run_device, u.verdict AS run_verdict, u.attempt AS run_attempt, t.status AS task_status, t.outcome AS task_outcome, \(blocked)
        FROM routines r
        LEFT JOIN routine_runs u ON u.id = (SELECT MAX(id) FROM routine_runs WHERE routine_id = r.id)
        LEFT JOIN tasks t ON t.id = u.task_id
        """

    private static func fetch(_ db: Database, id: String) throws -> Routine? {
        try Row.fetchOne(db, sql: select + " WHERE r.id = ?", arguments: [id]).map(routine)
    }

    private static func run(_ row: Row) throws -> RoutineRun {
        RoutineRun(id: try row.decode(forColumn: "id"), routineID: try row.decode(forColumn: "routine_id"), slotAt: try row.decode(forColumn: "slot_at"), startedAt: try row.decode(forColumn: "started_at"),
                   kind: RoutineRun.Kind(rawValue: try row.decode(forColumn: "kind")) ?? .skipped, note: try row.decode(forColumn: "note"), taskID: try row.decode(forColumn: "task_id"),
                   taskStatus: (try row.decode(forColumn: "task_status") as String?).flatMap(TaskStatus.init), taskOutcome: (try row.decode(forColumn: "task_outcome") as String?).flatMap(TaskOutcome.init),
                   taskBlocked: try row.decode(forColumn: "task_blocked"), summary: try row.decode(forColumn: "summary"), read: try row.decode(forColumn: "read"),
                   skip: (try row.decode(forColumn: "skip") as String?).flatMap(RunSkip.init), device: try row.decode(forColumn: "device"),
                   verdict: (try row.decode(forColumn: "verdict") as String?).flatMap(RunVerdict.init), attempt: try row.decode(forColumn: "attempt"))
    }

    /// A row that no longer decodes is skipped and logged, never fatal.
    private static func readable(_ row: Row) -> Routine? {
        do { return try routine(row) } catch { RickLog.error("Skipped unreadable routine \(row["id"] as String? ?? "?"): \(error.localizedDescription)"); return nil }
    }

    private static func routine(_ row: Row) throws -> Routine {
        let last: RoutineRun? = try (row["run_id"] as Int64?).map { id in
            RoutineRun(id: id, routineID: try row.decode(forColumn: "id"), slotAt: try row.decode(forColumn: "slot_at"), startedAt: try row.decode(forColumn: "started_at"),
                       kind: RoutineRun.Kind(rawValue: try row.decode(forColumn: "kind")) ?? .skipped, note: try row.decode(forColumn: "note"), taskID: try row.decode(forColumn: "run_task_id"),
                       taskStatus: (try row.decode(forColumn: "task_status") as String?).flatMap(TaskStatus.init), taskOutcome: (try row.decode(forColumn: "task_outcome") as String?).flatMap(TaskOutcome.init),
                       taskBlocked: try row.decode(forColumn: "task_blocked"), summary: try row.decode(forColumn: "run_summary"), read: try row.decode(forColumn: "run_read"),
                       skip: (try row.decode(forColumn: "run_skip") as String?).flatMap(RunSkip.init), device: try row.decode(forColumn: "run_device"),
                       verdict: (try row.decode(forColumn: "run_verdict") as String?).flatMap(RunVerdict.init), attempt: try row.decode(forColumn: "run_attempt"))
        }
        let prompt: String = try row.decode(forColumn: "prompt"), now = Date.now
        let hash: String? = try row.decode(forColumn: "grants_hash")
        let grants = hash == nil || hash == PromptHash.of(prompt) ? ((try? decoder.decode([ApprovalGrant].self, from: Data((row["grants_json"] as String? ?? "[]").utf8))) ?? []).filter { !isStale($0, at: now) } : []
        return Routine(id: try row.decode(forColumn: "id"), name: try row.decode(forColumn: "name"), prompt: prompt,
                       schedule: try decoder.decode(RoutineSchedule.self, from: Data((try row.decode(forColumn: "schedule_json") as String).utf8)),
                       zone: try row.decode(forColumn: "zone"), missed: MissedPolicy(rawValue: try row.decode(forColumn: "missed")) ?? .run,
                       check: try (row["check_json"] as String?).map { try decoder.decode(RoutineCheck.self, from: Data($0.utf8)) },
                       enabled: try row.decode(forColumn: "enabled"), nextAt: try row.decode(forColumn: "next_at"), createdAt: try row.decode(forColumn: "created_at"), lastRun: last,
                       grants: grants,
                       action: RoutineAction(rawValue: try row.decode(forColumn: "action")) ?? .prompt, status: RoutineStatus(rawValue: try row.decode(forColumn: "status")) ?? .dismissed, timer: try row.decode(forColumn: "timer"),
                       notifiedAt: try row.decode(forColumn: "notified_at"), completedAt: try row.decode(forColumn: "completed_at"), chatID: try row.decode(forColumn: "chat_id"),
                       meetingID: try row.decode(forColumn: "meeting_id"), taskID: try row.decode(forColumn: "task_id"),
                       options: (try? decoder.decode(RoutineOptions.self, from: Data((row["options_json"] as String? ?? "{}").utf8))) ?? RoutineOptions(),
                       retryNext: try row.decode(forColumn: "retry_next"), retryAttempt: try row.decode(forColumn: "retry_attempt"), file: try fileRef(row))
    }

    /// The file part of a row: its cached summary, and whether the phone's change to it still waits for the Mac. A routine the phone made that the Mac has not yet written has a pending proposal and no file yet.
    private static func fileRef(_ row: Row) throws -> RoutineFileRef? {
        let path: String? = try row.decode(forColumn: "file_path"), proposed: Date? = try row.decode(forColumn: "proposed_at"), handled: Date? = try row.decode(forColumn: "proposed_handled_at")
        let pending = proposed.map { handled == nil || $0 > handled! } ?? false
        guard path != nil || pending else { return nil }
        let summary = (try row.decode(forColumn: "file_summary") as String?).flatMap { try? decoder.decode(RoutineFileSummary.self, from: Data($0.utf8)) }
            ?? RoutineFileSummary(fileName: ((path ?? "") as NSString).lastPathComponent, displayPath: path ?? "")
        return RoutineFileRef(path: path ?? "", hash: (try row.decode(forColumn: "file_hash") as String?) ?? "", summary: summary, proposalPending: pending, proposalError: try row.decode(forColumn: "proposal_error"))
    }
}

// MARK: routines defined by files

/// A routine file as `RoutineFiles` read it, ready to cache in its row.
struct CachedRoutineFile: Sendable {
    var path: String
    var hash: String
    var text: String
    var summary: RoutineFileSummary
    /// Nil when the file has problems, which `summary.issues` lists.
    var file: RoutineFile?
}

extension RoutineStore {
    /// The text of a routine's file as the Mac last read it, nil when the routine has no file.
    public func fileText(of id: String) async throws -> String? {
        try await writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT file_text FROM routines WHERE id = ?", arguments: [id]) }
    }

    /// How many live prompt routines count against `maxRoutines`. The heartbeat is not one of them.
    func promptRoutineCount() async throws -> Int {
        try await writer.shieldedRead { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines WHERE status IN ('open', 'snoozed') AND action = 'prompt' AND task_id IS NULL AND id <> ?", arguments: [RoutineFiles.heartbeatID])!
        }
    }

    /// Makes a row match its file: inserts it, or updates the definition from the file. The switch is the person's: it changes only when `enabled` is given, and a new row from a file Rick did not write starts off.
    /// The next time moves only when the schedule, the zone or the switch changed. A file with problems keeps its row, blanks the prompt and clears the next time, so nothing runs from it until it is fixed, and the switch it had comes back with the fix.
    /// Grants that came from the allow list stay while the list still has them, and the others stay while the prompt is unchanged. O(grants) beyond the writes.
    @discardableResult
    func applyFile(_ id: String, _ cached: CachedRoutineFile, enabled: Bool?, now: Date, system: TimeZone) async throws -> Routine {
        let applied = try await writer.shieldedWrite { db -> Routine in
            let old = try Self.fetch(db, id: id)
            var (summary, file) = (cached.summary, cached.file)
            if file != nil, old == nil, id != RoutineFiles.heartbeatID,
               try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM routines WHERE status IN ('open', 'snoozed') AND action = 'prompt' AND task_id IS NULL AND id <> ?", arguments: [RoutineFiles.heartbeatID])! >= Self.maxRoutines {
                summary.issues.append(RoutineFileIssue(line: nil, message: "Too many routines: Rick keeps at most \(Self.maxRoutines). Remove one first."))
                file = nil
            }
            let json = String(decoding: try Self.encoder.encode(summary), as: UTF8.self)
            guard let old else {
                let stem = (cached.path as NSString).lastPathComponent.replacingOccurrences(of: ".md", with: "")
                let draft = file?.draft ?? RoutineDraft(name: stem.isEmpty ? "Routine" : stem, prompt: "", schedule: .every(seconds: 86_400))
                let on = file != nil && enabled == true
                let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? system
                try db.execute(sql: """
                    INSERT INTO routines (id, name, prompt, schedule_json, zone, computed_zone, missed, check_json, check_state, enabled, next_at, created_at, updated_at, action, status, options_json, grants_hash,
                                          file_path, file_hash, file_text, file_summary)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'prompt', 'open', ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, draft.name, draft.prompt, String(decoding: try Self.encoder.encode(draft.schedule), as: UTF8.self), draft.zone, draft.zone == nil ? system.identifier : nil, draft.missed.rawValue,
                                     try draft.check.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }, draft.check?.fingerprint(), on, on ? draft.schedule.next(after: now, in: zone) : nil, now, now,
                                     String(decoding: try Self.encoder.encode(draft.options), as: UTF8.self), PromptHash.of(draft.prompt), cached.path, cached.hash, cached.text, json])
                return try Self.fetch(db, id: id)!
            }
            guard let file else {
                try db.execute(sql: "UPDATE routines SET prompt = '', next_at = NULL, updated_at = ?, file_path = ?, file_hash = ?, file_text = ?, file_summary = ? WHERE id = ?", arguments: [now, cached.path, cached.hash, cached.text, json, id])
                return try Self.fetch(db, id: id)!
            }
            let draft = file.draft
            let on = enabled ?? old.enabled
            let moved = draft.schedule != old.schedule || draft.zone != old.zone || on != old.enabled || (on && old.isLive && old.nextAt == nil)
            let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? system
            let next = on ? (moved ? draft.schedule.next(after: now, in: zone) : old.nextAt) : nil
            let storedGrants = try String.fetchOne(db, sql: "SELECT grants_json FROM routines WHERE id = ?", arguments: [id]) ?? "[]"
            let storedHash = try String.fetchOne(db, sql: "SELECT grants_hash FROM routines WHERE id = ?", arguments: [id])
            let grants = (try? Self.decoder.decode([ApprovalGrant].self, from: Data(storedGrants.utf8))) ?? []
            let sameBody = (storedHash ?? PromptHash.of(old.prompt)) == PromptHash.of(draft.prompt)
            let kept = grants.filter { $0.source == "file" ? file.allow.contains($0.key) : sameBody }
            try db.execute(sql: """
                UPDATE routines SET name = ?, prompt = ?, schedule_json = ?, zone = ?, computed_zone = ?, missed = ?, check_json = ?, action = 'prompt', options_json = ?,
                    check_state = CASE WHEN ? THEN check_state ELSE ? END, enabled = ?, next_at = ?, updated_at = ?,
                    status = CASE WHEN ? AND ? IS NOT NULL THEN 'open' ELSE status END, completed_at = CASE WHEN ? AND ? IS NOT NULL THEN NULL ELSE completed_at END,
                    retry_attempt = CASE WHEN ? THEN 0 ELSE retry_attempt END, retry_next = CASE WHEN ? THEN NULL ELSE retry_next END,
                    grants_json = ?, grants_hash = ?, file_path = ?, file_hash = ?, file_text = ?, file_summary = ? WHERE id = ?
                """, arguments: [draft.name, draft.prompt, String(decoding: try Self.encoder.encode(draft.schedule), as: UTF8.self), draft.zone, draft.zone == nil ? system.identifier : nil, draft.missed.rawValue,
                                 try draft.check.map { String(decoding: try Self.encoder.encode($0), as: UTF8.self) }, String(decoding: try Self.encoder.encode(draft.options), as: UTF8.self),
                                 draft.check == old.check, draft.check?.fingerprint(), on, next, now, moved, next, moved, next, moved, moved,
                                 String(decoding: try Self.encoder.encode(kept), as: UTF8.self), PromptHash.of(draft.prompt), cached.path, cached.hash, cached.text, json, id])
            return try Self.fetch(db, id: id)!
        }
        announce()
        return applied
    }

    /// Flips `needsApproval` in a row's cached summary, which syncs, after an approval is recorded or lapses. Nothing happens when it already says so.
    func setNeedsApproval(_ id: String, _ needs: Bool) async throws {
        try await writer.shieldedWrite { db in
            guard let text = try String.fetchOne(db, sql: "SELECT file_summary FROM routines WHERE id = ?", arguments: [id]), var summary = try? Self.decoder.decode(RoutineFileSummary.self, from: Data(text.utf8)), summary.needsApproval != needs else { return }
            summary.needsApproval = needs
            try db.execute(sql: "UPDATE routines SET file_summary = ? WHERE id = ?", arguments: [String(decoding: try Self.encoder.encode(summary), as: UTF8.self), id])
        }
        NotificationCenter.default.post(name: .rickRoutinesChanged, object: nil)
    }
}
