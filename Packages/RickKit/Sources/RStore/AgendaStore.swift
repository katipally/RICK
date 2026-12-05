import Foundation
import GRDB
import RCore
import RHome

public struct AgendaError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum AgendaKind: String, Codable, Sendable, CaseIterable { case reminder, timer, followUp, watch }
public enum AgendaStatus: String, Codable, Sendable { case open, paused, snoozed, done, dismissed }
public enum WatchOutcome: String, Codable, Sendable, CaseIterable { case noChange, progress, done, blocked, needsAttention }
/// What a watch reads in code before any model runs. The same reading as last time means nothing changed.
public enum WatchCheck: Codable, Sendable, Equatable { case page(URL), file(String), none }

/// Minutes after local midnight. The window may wrap past midnight; equal ends mean the whole day.
public struct ActiveHours: Codable, Sendable, Equatable {
    public var startMinute: Int
    public var endMinute: Int
    public init(startMinute: Int, endMinute: Int) { self.startMinute = startMinute; self.endMinute = endMinute }

    public func contains(minute: Int) -> Bool {
        startMinute == endMinute || (startMinute < endMinute ? (startMinute..<endMinute).contains(minute) : minute >= startMinute || minute < endMinute)
    }

    /// `date` when it falls in the window, else the next start of the window. O(1).
    public func moving(_ date: Date, in zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        guard !contains(minute: (parts.hour ?? 0) * 60 + (parts.minute ?? 0)) else { return date }
        let start = calendar.date(bySettingHour: startMinute / 60, minute: startMinute % 60, second: 0, of: date, matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward) ?? date
        return start > date ? start : calendar.date(byAdding: .day, value: 1, to: start) ?? start
    }
}

public struct AgendaDraft: Sendable, Equatable {
    public var kind: AgendaKind
    public var title: String
    public var note: String
    public var cadence: Cadence
    public var zone: String?
    public var activeHours: ActiveHours?
    public var check: WatchCheck?
    public var chatID: String?
    public var taskID: TaskID?
    public init(kind: AgendaKind, title: String, note: String = "", cadence: Cadence, zone: String? = nil, activeHours: ActiveHours? = nil, check: WatchCheck? = nil, chatID: String? = nil, taskID: TaskID? = nil) {
        self.kind = kind; self.title = title; self.note = note; self.cadence = cadence; self.zone = zone; self.activeHours = activeHours; self.check = check; self.chatID = chatID; self.taskID = taskID
    }
}

public struct AgendaItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: AgendaKind
    public var title: String
    public var note: String
    public var cadence: Cadence
    public var zone: String?
    public var activeHours: ActiveHours?
    public var check: WatchCheck?
    public var checkState: String?
    public var status: AgendaStatus
    public var nextAt: Date?
    /// When a reminder was surfaced and the person has not yet finished it.
    public var notifiedAt: Date?
    public var completedAt: Date?
    public var chatID: String?
    public var taskID: TaskID?
    public var outcome: WatchOutcome?
    public var outcomeNote: String?
    public var outcomeAt: Date?
    /// What the last delivered watch ping was about, so the same news never pings twice.
    public var matter: String?
    public var costUSD: Double
    public var createdAt: Date
    public var updatedAt: Date

    public var isLive: Bool { status == .open || status == .snoozed }
    /// Live and asking for attention: a reminder surfaced and not yet finished, or anything whose time has come.
    public func isDue(at now: Date) -> Bool {
        isLive && (((kind == .reminder || kind == .timer) && notifiedAt != nil) || (nextAt ?? .distantFuture) <= now)
    }

    public func timeZone(system: TimeZone = .autoupdatingCurrent) -> TimeZone { zone.flatMap(TimeZone.init(identifier:)) ?? system }
}

public struct AgendaRun: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable { case claimed, running, finished, quiet, skipped, crashed }
    public var id: Int64
    public var itemID: String
    public var slotAt: Date
    public var attempt: Int
    public var state: State
    public var startedAt: Date
    public var endedAt: Date?
    public var taskID: TaskID?
    public var outcome: WatchOutcome?
    public var note: String
    public var costUSD: Double
}

extension Notification.Name {
    /// Posted when the time anything comes due may have moved, so the scheduler plans its next wake again.
    public static let rickScheduleChanged = Notification.Name("RickScheduleChanged")
    /// Posted when an agenda list on screen may need to change.
    public static let rickAgendaChanged = Notification.Name("RickAgendaChanged")
}

extension NotificationCenter {
    public func announceScheduleChange() { post(name: .rickScheduleChanged, object: nil) }
}

/// Reminders, timers, follow-ups and watches. `updated_at` moves only for a change someone made (add, edit, status), never for the scheduler's own bookkeeping, so a phone's edit is not lost to a run.
/// A slot runs once: claiming it inserts a unique run row, so two schedulers, or one restarted, never run it twice.
public actor AgendaStore {
    public static let maxWatches = 50, maxActive = 2_000, keptRuns = 50
    public static let maxTitle = 200
    static let maxNote = 500, maxWatchTitle = 80, maxInstructions = 4_000, keptEnded = 500
    /// A slot later than this after its time counts as missed: it runs once and the next comes from now.
    public static let grace: TimeInterval = 600
    public static let followUpLabel = "your follow-up: "
    private static let activeTasks = "('queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused')"

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) { self.writer = writer }

    // MARK: editing

    /// Throws what `add` would throw about the draft itself, so a person is never asked to approve one that cannot be stored.
    public static func validate(_ draft: AgendaDraft, now: Date) throws {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let longest = draft.kind == .watch ? maxWatchTitle : maxTitle
        guard !title.isEmpty, title.count <= longest, !title.contains(where: \.isNewline) else { throw AgendaError("A title takes 1 to \(longest) characters on one line.") }
        try draft.cadence.validate()
        if let zone = draft.zone, TimeZone(identifier: zone) == nil { throw AgendaError("\(zone) is not a time zone name such as Europe/Berlin.") }
        if case .once(let date) = draft.cadence, date <= now { throw AgendaError("That time has already passed.") }
        if let hours = draft.activeHours, ![hours.startMinute, hours.endMinute].allSatisfy((0..<1440).contains) { throw AgendaError("Active hours take times from 00:00 to 23:59.") }
        switch draft.kind {
        case .followUp:
            guard draft.taskID != nil else { throw AgendaError("A follow-up needs a chat or task to continue.") }
            guard !draft.cadence.repeats else { throw AgendaError("A follow-up happens once.") }
        case .watch:
            let note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !note.isEmpty, note.count <= maxInstructions else { throw AgendaError("A watch takes instructions of 1 to \(maxInstructions.formatted()) characters.") }
            guard draft.cadence.repeats else { throw AgendaError("A watch repeats: give how often to check.") }
            if case .every(let seconds) = draft.cadence, seconds < Cadence.minimumWatchInterval { throw AgendaError("A watch checks at most every \(Cadence.minimumWatchInterval / 60) minutes.") }
            if case .file(let path)? = draft.check, !path.hasPrefix("/") || path.count > 1024 { throw AgendaError("A watched file needs an absolute path.") }
        case .reminder, .timer: break
        }
    }

    public func add(_ draft: AgendaDraft, now: Date) async throws -> AgendaItem {
        try Self.validate(draft, now: now)
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines), note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "a_" + UUID().uuidString.prefix(8).lowercased()
        let zone = draft.zone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent
        let next = draft.cadence.next(after: now, in: zone).map { draft.activeHours?.moving($0, in: zone) ?? $0 }
        let cadence = try Self.json(draft.cadence), check = try draft.check.map(Self.json)
        let added = try await writer.shieldedWrite { db in
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda WHERE status IN ('open', 'snoozed')")! < Self.maxActive else { throw AgendaError("Rick keeps at most \(Self.maxActive) open items. Finish or delete some first.") }
            if draft.kind == .watch {
                guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda WHERE kind = 'watch' AND status IN ('open', 'snoozed', 'paused')")! < Self.maxWatches else { throw AgendaError("Rick keeps at most \(Self.maxWatches) watches. Delete one first.") }
            }
            try db.execute(sql: """
                INSERT INTO agenda (id, kind, title, note, cadence_json, zone, active_start, active_end, check_json, status, next_at, chat_id, task_id, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', ?, ?, ?, ?, ?)
                """, arguments: [id, draft.kind.rawValue, title, draft.kind == .watch ? note : String(note.prefix(Self.maxNote)), cadence, draft.zone, draft.activeHours?.startMinute, draft.activeHours?.endMinute, check,
                                 next, draft.chatID, draft.taskID, now, now])
            return try Self.fetch(db, id)!
        }
        announce()
        return added
    }

    public func item(_ id: String) async throws -> AgendaItem? { try await writer.shieldedRead { db in try Self.fetch(db, id) } }

    /// Soonest first, then those with no next time. O(n log n) in the items of those kinds.
    public func list(_ kinds: Set<AgendaKind>, includeEnded: Bool = false) async throws -> [AgendaItem] {
        let kinds = kinds.map(\.rawValue)
        return try await writer.shieldedRead { db in
            try Self.items(db, sql: "SELECT * FROM agenda WHERE kind IN (\(databaseQuestionMarks(count: kinds.count)))\(includeEnded ? "" : " AND status NOT IN ('done', 'dismissed')") ORDER BY next_at IS NULL, next_at, created_at",
                           StatementArguments(kinds))
        }
    }

    /// Live items whose time has come, earliest first. O(log n + limit) on `agenda_due`.
    public func due(at now: Date, limit: Int) async throws -> [AgendaItem] {
        try await writer.shieldedRead { db in
            try Self.items(db, sql: "SELECT * FROM agenda WHERE status IN ('open', 'snoozed') AND next_at IS NOT NULL AND next_at <= ? ORDER BY next_at LIMIT ?", [now, max(limit, 0)])
        }
    }

    /// The earliest time a live item comes due after `now`. O(log n) on `agenda_due`.
    public func nextDue(after now: Date) async throws -> Date? {
        try await writer.shieldedRead { db in try Date.fetchOne(db, sql: "SELECT MIN(next_at) FROM agenda WHERE status IN ('open', 'snoozed') AND next_at IS NOT NULL AND next_at > ?", arguments: [now]) }
    }

    /// Live follow-ups a task holds.
    public func followUps(of task: TaskID) async throws -> [AgendaItem] {
        try await writer.shieldedRead { db in try Self.items(db, sql: "SELECT * FROM agenda WHERE task_id = ? AND kind = 'followUp' AND status IN ('open', 'snoozed')", [task]) }
    }

    /// `open` resumes a paused item from now, `paused` keeps it without running, `done` and `dismissed` end it.
    public func setStatus(_ id: String, _ status: AgendaStatus, now: Date) async throws -> AgendaItem? {
        let result = try await writer.shieldedWrite { db -> AgendaItem? in
            guard let item = try Self.fetch(db, id) else { return nil }
            switch status {
            case .open, .snoozed:
                let next = item.status == .paused ? Self.next(of: item, after: now, slot: nil) : item.nextAt
                try db.execute(sql: "UPDATE agenda SET status = ?, next_at = ?, updated_at = ? WHERE id = ?", arguments: [status.rawValue, next, now, id])
            case .paused: try db.execute(sql: "UPDATE agenda SET status = 'paused', updated_at = ? WHERE id = ?", arguments: [now, id])
            case .done, .dismissed:
                try db.execute(sql: "UPDATE agenda SET status = ?, next_at = NULL, notified_at = NULL, completed_at = ?, updated_at = ? WHERE id = ?", arguments: [status.rawValue, now, now, id])
                try Self.pruneEnded(db)
            }
            return try Self.fetch(db, id)
        }
        announce()
        return result
    }

    /// Puts a live item off until `until`, when it comes up again.
    public func snooze(_ id: String, until: Date, now: Date) async throws -> AgendaItem? {
        let result = try await writer.shieldedWrite { db -> AgendaItem? in
            try db.execute(sql: "UPDATE agenda SET next_at = ?, status = 'snoozed', notified_at = NULL, updated_at = ? WHERE id = ? AND status IN ('open', 'snoozed')", arguments: [until, now, id])
            return db.changesCount == 1 ? try Self.fetch(db, id) : nil
        }
        announce()
        return result
    }

    /// A reminder was surfaced: it waits for the person, and a repeating one moves to its next time so it is not surfaced again meanwhile.
    public func markNotified(_ id: String, at: Date) async throws {
        try await writer.shieldedWrite { db in
            guard let item = try Self.fetch(db, id), item.isLive else { return }
            let next = item.nextAt.flatMap { Self.next(of: item, after: max(at, $0), slot: $0) }
            try db.execute(sql: "UPDATE agenda SET notified_at = ?, next_at = ?, status = 'open' WHERE id = ?", arguments: [at, next, id])
        }
        announce()
    }

    /// Ends a live once item as done. A repeating one finishes what it surfaced and keeps its cadence; one that has not come up yet skips that time instead.
    public func complete(_ id: String, at: Date) async throws -> AgendaItem? {
        let result = try await writer.shieldedWrite { db -> AgendaItem? in
            guard let item = try Self.fetch(db, id), item.isLive else { return try Self.fetch(db, id) }
            if item.cadence.repeats {
                let next = item.notifiedAt == nil ? item.nextAt.flatMap { Self.next(of: item, after: max(at, $0), slot: $0) } : item.nextAt
                try db.execute(sql: "UPDATE agenda SET next_at = ?, status = 'open', notified_at = NULL, completed_at = ?, updated_at = ? WHERE id = ?", arguments: [next, at, at, id])
            } else {
                try db.execute(sql: "UPDATE agenda SET status = 'done', next_at = NULL, notified_at = NULL, completed_at = ?, updated_at = ? WHERE id = ?", arguments: [at, at, id])
                try Self.pruneEnded(db)
            }
            return try Self.fetch(db, id)
        }
        announce()
        return result
    }

    /// Changes what is given. The next time moves only when the cadence or active hours changed, so renaming an item about to run does not push it back.
    public func edit(_ id: String, title: String?, note: String?, cadence: Cadence?, activeHours: ActiveHours?, now: Date) async throws -> AgendaItem? {
        guard let old = try await item(id) else { return nil }
        let draft = AgendaDraft(kind: old.kind, title: title ?? old.title, note: note ?? old.note, cadence: cadence ?? old.cadence, zone: old.zone, activeHours: activeHours ?? old.activeHours, check: old.check, chatID: old.chatID, taskID: old.taskID)
        // A once item left at the time it had may already be past, which is not a new past time.
        try Self.validate(draft, now: cadence == nil ? .distantPast : now)
        let moved = cadence != nil || activeHours != nil
        var changed = old
        changed.cadence = draft.cadence; changed.activeHours = draft.activeHours
        let next = moved ? Self.next(of: changed, after: now, slot: nil) : old.nextAt
        let encoded = try Self.json(draft.cadence), savedNote = draft.kind == .watch ? draft.note : String(draft.note.prefix(Self.maxNote))
        let result = try await writer.shieldedWrite { db -> AgendaItem? in
            try db.execute(sql: """
                UPDATE agenda SET title = ?, note = ?, cadence_json = ?, active_start = ?, active_end = ?, next_at = ?,
                    status = CASE WHEN ? AND status IN ('done', 'dismissed') THEN 'open' ELSE status END, completed_at = CASE WHEN ? AND status IN ('done', 'dismissed') THEN NULL ELSE completed_at END, updated_at = ?
                WHERE id = ?
                """, arguments: [draft.title.trimmingCharacters(in: .whitespacesAndNewlines), savedNote.trimmingCharacters(in: .whitespacesAndNewlines), encoded, draft.activeHours?.startMinute, draft.activeHours?.endMinute, next,
                                 moved && next != nil, moved && next != nil, now, id])
            return try Self.fetch(db, id)
        }
        announce()
        return result
    }

    public func remove(_ id: String) async throws -> AgendaItem? {
        let removed = try await writer.shieldedWrite { db -> AgendaItem? in
            guard let item = try Self.fetch(db, id) else { return nil }
            try db.execute(sql: "DELETE FROM agenda WHERE id = ?", arguments: [id])
            return item
        }
        announce()
        return removed
    }

    /// After the system time zone changed, moves each open item that follows it onto its next time in the new zone: a daily clock time, or a time held to active hours.
    /// An item with its own zone, a one-off time, a plain interval and a snooze keep their instant. Returns how many moved. O(n) in the open items.
    @discardableResult
    public func rezone(now: Date) async throws -> Int {
        let moved = try await writer.shieldedWrite { db -> Int in
            var moved = 0
            for item in try Self.items(db, sql: "SELECT * FROM agenda WHERE status = 'open' AND zone IS NULL AND next_at > ?", [now]) {
                let wallClock = if case .daily = item.cadence { true } else { item.activeHours != nil }
                guard wallClock, let next = Self.next(of: item, after: now, slot: item.nextAt), next != item.nextAt else { continue }
                try db.execute(sql: "UPDATE agenda SET next_at = ? WHERE id = ?", arguments: [next, item.id])
                moved += 1
            }
            return moved
        }
        if moved > 0 { announce() }
        return moved
    }

    // MARK: running

    /// Claims `slot` of a live item for one run and moves the item to its next time. Nil when that slot and attempt were already claimed, or the item is not live.
    /// A slot missed while the Mac slept runs once, and the next time comes from `now`, on the cadence's grid.
    public func claim(_ id: String, slot: Date, attempt: Int, now: Date) async throws -> AgendaRun? {
        let run = try await writer.shieldedWrite { db -> AgendaRun? in
            guard let item = try Self.fetch(db, id), item.isLive else { return nil }
            try db.execute(sql: "INSERT OR IGNORE INTO agenda_runs (item_id, slot_at, attempt, state, started_at) VALUES (?, ?, ?, 'claimed', ?)", arguments: [id, slot, attempt, now])
            guard db.changesCount == 1 else { return nil }
            let run = db.lastInsertedRowID
            if attempt == 0 {
                let next = Self.next(of: item, after: max(now, slot), slot: slot)
                try db.execute(sql: """
                    UPDATE agenda SET next_at = :next, status = CASE WHEN :ends THEN 'done' ELSE 'open' END, completed_at = CASE WHEN :ends THEN :now ELSE completed_at END WHERE id = :id
                    """, arguments: ["next": next, "ends": next == nil, "now": now, "id": id])
            }
            try Self.pruneRuns(db, of: id)
            return try Self.fetchRun(db, run)
        }
        if run != nil { announce() }
        return run
    }

    /// Ties a claimed run to its task. A watch also names the task of its latest run, for the screens that link to it.
    public func started(run: Int64, task: TaskID) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE agenda_runs SET state = 'running', task_id = ? WHERE id = ?", arguments: [task, run])
            try db.execute(sql: "UPDATE agenda SET task_id = ? WHERE kind = 'watch' AND id = (SELECT item_id FROM agenda_runs WHERE id = ?)", arguments: [task, run])
        }
    }

    /// Ends a run. A watch outcome is kept on the item with what the run cost, and `matter`, when given, becomes what the last ping was about.
    public func finish(run: Int64, state: AgendaRun.State, outcome: WatchOutcome?, note: String, costUSD: Double, matter: String?, now: Date) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE agenda_runs SET state = ?, outcome = ?, note = ?, cost_usd = cost_usd + ?, ended_at = ? WHERE id = ?", arguments: [state.rawValue, outcome?.rawValue, note, costUSD, now, run])
            try db.execute(sql: """
                UPDATE agenda SET outcome = COALESCE(:outcome, outcome), outcome_note = CASE WHEN :outcome IS NULL THEN outcome_note ELSE :note END, outcome_at = CASE WHEN :outcome IS NULL THEN outcome_at ELSE :now END,
                    matter = COALESCE(:matter, matter), cost_usd = cost_usd + :cost
                WHERE id = (SELECT item_id FROM agenda_runs WHERE id = :run)
                """, arguments: ["outcome": outcome?.rawValue, "note": note, "now": now, "matter": matter, "cost": costUSD, "run": run])
        }
        announce()
    }

    /// After a crash or quit: a claimed or running run whose task is not alive is marked crashed, and a first attempt is claimed once more as attempt 1, which is returned for the caller to start.
    /// Live follow-ups whose task is gone or finished can never continue, so they are dismissed. O(r) in the unfinished runs, on `agenda_runs_open`.
    public func recover(now: Date, isLive: @Sendable (TaskID) async -> Bool) async throws -> [AgendaRun] {
        let open = try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM agenda_runs WHERE state IN ('claimed', 'running')").map(Self.run) }
        var dead: [AgendaRun] = []
        for run in open { if let task = run.taskID, await isLive(task) { continue } else { dead.append(run) } }
        let requeued = try await writer.shieldedWrite { [dead] db -> [AgendaRun] in
            var requeued: [AgendaRun] = []
            for run in dead {
                try db.execute(sql: "UPDATE agenda_runs SET state = 'crashed', ended_at = ?, note = 'Rick quit before this run ended.' WHERE id = ?", arguments: [now, run.id])
                guard run.attempt == 0, try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM agenda WHERE id = ?)", arguments: [run.itemID]) == true else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO agenda_runs (item_id, slot_at, attempt, state, started_at) VALUES (?, ?, 1, 'claimed', ?)", arguments: [run.itemID, run.slotAt, now])
                if db.changesCount == 1, let again = try Self.fetchRun(db, db.lastInsertedRowID) { requeued.append(again) }
            }
            try db.execute(sql: """
                UPDATE agenda SET status = 'dismissed', next_at = NULL, completed_at = :now
                WHERE kind = 'followUp' AND status IN ('open', 'snoozed') AND NOT EXISTS (SELECT 1 FROM tasks t WHERE t.id = agenda.task_id AND t.status IN \(Self.activeTasks))
                """, arguments: ["now": now])
            try Self.pruneEnded(db)
            return requeued
        }
        announce()
        return requeued
    }

    /// Runs claimed or running now, across all items. O(open runs) on `agenda_runs_open`.
    public func openRuns() async throws -> Int {
        try await writer.shieldedRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agenda_runs WHERE state IN ('claimed', 'running')") ?? 0 }
    }

    /// Newest first. O(log n + limit) on the item's run rows.
    public func runs(of id: String, limit: Int) async throws -> [AgendaRun] {
        try await writer.shieldedRead { db in try Row.fetchAll(db, sql: "SELECT * FROM agenda_runs WHERE item_id = ? ORDER BY id DESC LIMIT ?", arguments: [id, max(limit, 0)]).map(Self.run) }
    }

    /// The run a task belongs to, for the engine to finish when the task ends.
    public func run(of task: TaskID) async throws -> AgendaRun? {
        try await writer.shieldedRead { db in try Row.fetchOne(db, sql: "SELECT * FROM agenda_runs WHERE task_id = ? ORDER BY id DESC LIMIT 1", arguments: [task]).map(Self.run) }
    }

    /// The last reading of a watch's check. Local: not synced.
    public func setCheckState(_ id: String, _ state: String?) async throws {
        try await writer.shieldedWrite { db in try db.execute(sql: "UPDATE agenda SET check_state = ? WHERE id = ?", arguments: [state, id]) }
    }

    // MARK: rows

    /// The first time after `after` on the item's cadence, moved into its active hours.
    private static func next(of item: AgendaItem, after: Date, slot: Date?) -> Date? {
        let zone = item.timeZone()
        return item.cadence.next(after: after, slot: slot, in: zone).map { item.activeHours?.moving($0, in: zone) ?? $0 }
    }

    private static func pruneRuns(_ db: Database, of id: String) throws {
        try db.execute(sql: "DELETE FROM agenda_runs WHERE item_id = ? AND id <= COALESCE((SELECT id FROM agenda_runs WHERE item_id = ? ORDER BY id DESC LIMIT 1 OFFSET ?), 0)", arguments: [id, id, keptRuns])
    }

    /// Keeps the newest `keptEnded` ended items. Their runs go with them.
    private static func pruneEnded(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM agenda WHERE status IN ('done', 'dismissed') AND rowid NOT IN (SELECT rowid FROM agenda WHERE status IN ('done', 'dismissed') ORDER BY completed_at DESC, rowid DESC LIMIT ?)", arguments: [keptEnded])
    }

    private nonisolated func announce() {
        NotificationCenter.default.post(name: .rickAgendaChanged, object: nil)
        NotificationCenter.default.announceScheduleChange()
    }

    static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = .sortedKeys; return encoder }()
    static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()
    static func json(_ value: some Encodable) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }

    private static func fetch(_ db: Database, _ id: String) throws -> AgendaItem? { try items(db, sql: "SELECT * FROM agenda WHERE id = ?", [id]).first }

    /// A row that no longer decodes is skipped and logged, so one bad row never hides the rest.
    private static func items(_ db: Database, sql: String, _ arguments: StatementArguments) throws -> [AgendaItem] {
        try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap { row in
            do { return try item(row) } catch { RickLog.error("Skipped unreadable agenda item \(row["id"] as String? ?? "?"): \(error.localizedDescription)"); return nil }
        }
    }

    private static func item(_ row: Row) throws -> AgendaItem {
        let start: Int? = row["active_start"], end: Int? = row["active_end"]
        return AgendaItem(id: row["id"], kind: try decodeRaw(row["kind"]), title: row["title"], note: row["note"],
                          cadence: try decoder.decode(Cadence.self, from: Data((row["cadence_json"] as String).utf8)), zone: row["zone"],
                          activeHours: start.flatMap { start in end.map { ActiveHours(startMinute: start, endMinute: $0) } },
                          check: try (row["check_json"] as String?).map { try decoder.decode(WatchCheck.self, from: Data($0.utf8)) }, checkState: row["check_state"],
                          status: try decodeRaw(row["status"]), nextAt: row["next_at"], notifiedAt: row["notified_at"], completedAt: row["completed_at"], chatID: row["chat_id"], taskID: row["task_id"],
                          outcome: (row["outcome"] as String?).flatMap(WatchOutcome.init(rawValue:)), outcomeNote: row["outcome_note"], outcomeAt: row["outcome_at"], matter: row["matter"],
                          costUSD: row["cost_usd"], createdAt: row["created_at"], updatedAt: row["updated_at"])
    }

    private static func fetchRun(_ db: Database, _ id: Int64) throws -> AgendaRun? { try Row.fetchOne(db, sql: "SELECT * FROM agenda_runs WHERE id = ?", arguments: [id]).map(run) }

    private static func run(_ row: Row) throws -> AgendaRun {
        AgendaRun(id: row["id"], itemID: row["item_id"], slotAt: row["slot_at"], attempt: row["attempt"], state: try decodeRaw(row["state"]), startedAt: row["started_at"], endedAt: row["ended_at"],
                  taskID: row["task_id"], outcome: (row["outcome"] as String?).flatMap(WatchOutcome.init(rawValue:)), note: row["note"], costUSD: row["cost_usd"])
    }

    private static func decodeRaw<T: RawRepresentable>(_ raw: String) throws -> T where T.RawValue == String {
        guard let value = T(rawValue: raw) else { throw AgendaError("Unknown value \(raw).") }
        return value
    }
}
