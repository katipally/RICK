import Foundation
import GRDB
import RChat
import RHome

public enum GoalStatus: String, Codable, Sendable, CaseIterable { case active, paused, done, dropped }

/// How often Rick asks how a goal is going. It is a repeating reminder in Rick's routines, so it comes up where every reminder does.
public enum GoalCadence: String, Codable, Sendable, CaseIterable {
    case none, daily, weekly

    public var label: String {
        switch self {
        case .none: String(localized: "No check-ins", bundle: .module, comment: "Goal check-in choice")
        case .daily: String(localized: "Check in daily", bundle: .module, comment: "Goal check-in choice")
        case .weekly: String(localized: "Check in weekly", bundle: .module, comment: "Goal check-in choice")
        }
    }
}

public struct GoalMilestone: Codable, Sendable, Equatable, Hashable {
    public var title: String
    public var done: Bool
    /// Something outside the step stops it. A blocked step is not the next one to work on, and `note` says what is in the way.
    public var blocked: Bool
    /// What was done or what blocks it, in a line, written by a run or the person.
    public var note: String?
    public init(_ title: String, done: Bool = false, blocked: Bool = false, note: String? = nil) { self.title = title; self.done = done; self.blocked = blocked && !done; self.note = note }

    /// `blocked` and `note` came after the first goals were stored, so a step without them still reads.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try c.decode(String.self, forKey: .title), done: try c.decode(Bool.self, forKey: .done), blocked: try c.decodeIfPresent(Bool.self, forKey: .blocked) ?? false, note: try c.decodeIfPresent(String.self, forKey: .note))
    }
}

/// What a run does to one step of a goal.
public enum GoalStepState: String, Sendable, CaseIterable { case done, blocked, open }

/// A plan change Rick suggests. It waits on the goal until the person accepts or rejects it; a nil field stays as it is, and `milestones` replaces the whole list.
public struct GoalProposal: Codable, Sendable, Equatable {
    public var title: String?
    public var why: String?
    public var targetAt: Date?
    public var milestones: [String]?
    public var cadence: GoalCadence?
    /// Rick's reason, shown beside the change.
    public var reason: String
    public var proposedAt: Date

    public init(title: String? = nil, why: String? = nil, targetAt: Date? = nil, milestones: [String]? = nil, cadence: GoalCadence? = nil, reason: String = "", proposedAt: Date = .now) {
        self.title = title; self.why = why; self.targetAt = targetAt; self.milestones = milestones; self.cadence = cadence; self.reason = reason; self.proposedAt = proposedAt
    }

    public var isEmpty: Bool { title == nil && why == nil && targetAt == nil && milestones == nil && cadence == nil }

    /// What accepting would change, one line each, for the card that asks.
    public var changes: [String] {
        [title.map { String(localized: "Title: \($0)", bundle: .module, comment: "A suggested goal change; the argument is the new title") },
         why.map { String(localized: "Why: \($0)", bundle: .module, comment: "A suggested goal change; the argument is the new reason") },
         targetAt.map { String(localized: "Target: \($0.formatted(date: .abbreviated, time: .omitted))", bundle: .module, comment: "A suggested goal change; the argument is the new date") },
         milestones.map { String(localized: "Steps: \($0.joined(separator: "; "))", bundle: .module, comment: "A suggested goal change; the argument is the new list of steps") },
         cadence.map(\.label)].compactMap { $0 }
    }
}

public struct GoalDraft: Sendable, Equatable {
    public var title: String
    public var why: String?
    public var targetAt: Date?
    public var milestones: [String]
    public var cadence: GoalCadence
    /// Ids of the promise or follow-up this goal came from.
    public var links: [String]

    public init(title: String, why: String? = nil, targetAt: Date? = nil, milestones: [String] = [], cadence: GoalCadence = .none, links: [String] = []) {
        self.title = title; self.why = why; self.targetAt = targetAt; self.milestones = milestones; self.cadence = cadence; self.links = links
    }
}

public enum GoalDeadline: Sendable, Equatable { case none, ahead, soon, overdue }

public struct Goal: Sendable, Equatable, Identifiable {
    /// A target nearer than this is `soon`.
    public static let soonWithin: TimeInterval = 3 * 86_400

    public var id: String
    public var title: String
    public var why: String?
    public var targetAt: Date?
    public var status: GoalStatus
    /// Used only while there are no milestones.
    public var manualProgress: Double
    public var milestones: [GoalMilestone]
    public var cadence: GoalCadence
    /// The repeating reminder that asks for progress; set while the goal is active with a cadence.
    public var routineID: String?
    public var links: [String]
    public var proposal: GoalProposal?
    public var checkedAt: Date?
    public var checkNote: String?
    public var createdAt: Date
    public var updatedAt: Date

    /// 0...1: finished is whole, milestones count by their share, else what the person last said.
    public var progress: Double {
        if status == .done { return 1 }
        guard !milestones.isEmpty else { return manualProgress }
        return Double(milestones.lazy.filter(\.done).count) / Double(milestones.count)
    }

    public var nextMilestone: GoalMilestone? { milestones.first { !$0.done } }
    /// The step a run works on: the first that is neither finished nor blocked.
    public var nextWorkable: GoalMilestone? { milestones.first { !$0.done && !$0.blocked } }

    public func deadline(now: Date) -> GoalDeadline {
        guard status == .active || status == .paused, let targetAt else { return .none }
        let left = targetAt.timeIntervalSince(now)
        return left < 0 ? .overdue : left < Self.soonWithin ? .soon : .ahead
    }

    /// "Overdue", "Due in 2 days" or "Due Dec 5"; nil without a live target.
    public func deadlineLabel(now: Date) -> String? {
        guard let targetAt else { return nil }
        switch deadline(now: now) {
        case .none: return nil
        case .overdue: return String(localized: "Overdue", bundle: .module, comment: "Goal deadline chip")
        case .soon: return String(localized: "Due \(Date.RelativeFormatStyle(presentation: .named, unitsStyle: .wide).format(targetAt))", bundle: .module, comment: "Goal deadline chip; the argument is a relative time such as in 2 days")
        case .ahead: return String(localized: "Due \(targetAt.formatted(date: .abbreviated, time: .omitted))", bundle: .module, comment: "Goal deadline chip; the argument is a date")
        }
    }
}

public struct GoalError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension Notification.Name {
    /// A goal was made, changed or removed here or came from iCloud, so a list on screen may need to change.
    public static let rickGoalsChanged = Notification.Name("RickGoalsChanged")
}

/// What Rick tracks for the person over weeks: a goal, its milestones, and the check-ins that ask how it is going. One row per goal; the check-in is a reminder in `RoutineStore`,
/// made while the goal is active and has a cadence, and removed otherwise, so there is no second scheduler.
public actor GoalStore {
    public static let maxOpen = 50, maxTitle = 120, maxWhy = 500, maxMilestones = 12, maxMilestone = 120, maxNote = 500, maxLinks = 5
    /// The hour a check-in comes up, in the person's own zone. Weekly ones come up on Sunday.
    static let checkInHour = 18
    /// The hour a goal's daily work routine runs, when the person is likely to be working but may be idle.
    public static let workHour = 10

    private let writer: any DatabaseWriter
    private let routines: RoutineStore
    private var stopTask: (@Sendable (TaskID) async throws -> Void)?

    public init(database: RickDatabase) {
        writer = database.writer
        routines = RoutineStore(database: database)
    }

    /// Where a goal's routine runs still going are stopped when the routine goes. Set on the Mac, where they run.
    public func stopRuns(with stop: @escaping @Sendable (TaskID) async throws -> Void) { stopTask = stop }

    private func removeRoutine(_ id: String) async throws { try await routines.remove(id, stopping: stopTask) }

    static func install(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE goals (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                why TEXT,
                target_at DATETIME,
                status TEXT NOT NULL,
                progress REAL NOT NULL DEFAULT 0,
                milestones_json TEXT NOT NULL DEFAULT '[]',
                cadence TEXT NOT NULL DEFAULT 'none',
                routine_id TEXT,
                links_json TEXT NOT NULL DEFAULT '[]',
                proposal_json TEXT,
                checked_at DATETIME,
                check_note TEXT,
                created_at DATETIME NOT NULL,
                updated_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX goals_status ON goals (status, target_at)")
    }

    // MARK: reading

    /// Goals in `statuses`, active first, then by the nearest target, then the most recently changed. Sorted by the index on status and target, at most `limit` rows.
    public func list(_ statuses: Set<GoalStatus> = [.active, .paused], limit: Int = 200) async throws -> [Goal] {
        let wanted = statuses.map(\.rawValue)
        return try await writer.shieldedRead { db in
            var arguments: [(any DatabaseValueConvertible)?] = wanted
            arguments.append(limit)
            return try Row.fetchAll(db, sql: """
                SELECT * FROM goals WHERE status IN (\(databaseQuestionMarks(count: wanted.count)))
                ORDER BY CASE status WHEN 'active' THEN 0 WHEN 'paused' THEN 1 ELSE 2 END, target_at IS NULL, target_at, updated_at DESC LIMIT ?
                """, arguments: StatementArguments(arguments)).compactMap(Self.readable)
        }
    }

    public func goal(_ id: String) async throws -> Goal? { try await writer.shieldedRead { db in try Self.fetch(db, id) } }

    public func activeCount() async throws -> Int {
        try await writer.shieldedRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM goals WHERE status = 'active'")! }
    }

    // MARK: changing

    public func create(_ draft: GoalDraft, now: Date = .now) async throws -> Goal {
        var goal = Goal(id: "g_" + UUID().uuidString.prefix(8).lowercased(), title: try Self.title(draft.title), why: try Self.why(draft.why), targetAt: draft.targetAt, status: .active, manualProgress: 0,
                        milestones: try Self.milestones(draft.milestones).map { GoalMilestone($0) }, cadence: draft.cadence, routineID: nil, links: Array(draft.links.prefix(Self.maxLinks)),
                        proposal: nil, checkedAt: nil, checkNote: nil, createdAt: now, updatedAt: now)
        let open = try await writer.shieldedRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM goals WHERE status IN ('active', 'paused')")! }
        guard open < Self.maxOpen else { throw GoalError("Rick keeps at most \(Self.maxOpen) open goals. Finish or drop one first.") }
        goal.routineID = try await reconcile(goal, now: now)
        return try await store(goal)
    }

    public func setStatus(_ id: String, _ status: GoalStatus, now: Date = .now) async throws -> Goal {
        try await change(id, now: now) { $0.status = status }
    }

    public func toggleMilestone(_ id: String, at index: Int, now: Date = .now) async throws -> Goal {
        try await change(id, now: now) { goal in
            guard goal.milestones.indices.contains(index) else { throw GoalError("That goal has no step \(index + 1).") }
            goal.milestones[index].done.toggle()
            goal.milestones[index].blocked = false
        }
    }

    /// Records what the person said about progress. `percent` is for a goal with no milestones, whose progress follows them otherwise; `done` names milestones by number (from 1) or by words in the title.
    public func checkIn(_ id: String, note: String?, percent: Int?, done: [String], now: Date = .now) async throws -> Goal {
        try await change(id, now: now) { goal in
            if let percent {
                guard goal.milestones.isEmpty else { throw GoalError("This goal has steps, so its progress follows them. Name the finished ones in done.") }
                guard (0...100).contains(percent) else { throw GoalError("percent takes 0 to 100.") }
                goal.manualProgress = Double(percent) / 100
            }
            for name in done {
                let wanted = name.trimmingCharacters(in: .whitespaces)
                guard let at = Int(wanted).map({ $0 - 1 }).flatMap({ goal.milestones.indices.contains($0) ? $0 : nil }) ?? goal.milestones.firstIndex(where: { $0.title.localizedCaseInsensitiveContains(wanted) }) else {
                    throw GoalError("No step matches “\(wanted)”.")
                }
                goal.milestones[at].done = true
            }
            goal.checkedAt = now
            goal.checkNote = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : String($0.prefix(Self.maxNote)) }
        }
    }

    /// Leaves a plan change for the person to accept; a newer one replaces an older one that was not answered.
    public func propose(_ id: String, _ proposal: GoalProposal, now: Date = .now) async throws -> Goal {
        var checked = proposal
        checked.title = try proposal.title.map(Self.title)
        checked.why = try Self.why(proposal.why)
        checked.milestones = try proposal.milestones.map(Self.milestones)
        checked.reason = String(proposal.reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNote))
        checked.proposedAt = now
        guard !checked.isEmpty else { throw GoalError("Name what to change: title, why, by, milestones or cadence.") }
        let waiting = checked
        return try await change(id, now: now) { goal in
            guard goal.status == .active || goal.status == .paused else { throw GoalError("That goal is finished, so its plan no longer changes.") }
            goal.proposal = waiting
        }
    }

    /// Applies or drops the waiting proposal. Steps that keep their title keep their done mark. O(m) for m milestones.
    public func resolve(_ id: String, accepting: Bool, now: Date = .now) async throws -> Goal {
        try await change(id, now: now) { goal in
            guard let proposal = goal.proposal else { throw GoalError("That goal has no change waiting.") }
            goal.proposal = nil
            guard accepting else { return }
            if let title = proposal.title { goal.title = title }
            if let why = proposal.why { goal.why = why }
            if let target = proposal.targetAt { goal.targetAt = target }
            if let cadence = proposal.cadence { goal.cadence = cadence }
            if let steps = proposal.milestones {
                let kept = Dictionary(goal.milestones.map { ($0.title.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
                goal.milestones = steps.map { title in kept[title.lowercased()].map { GoalMilestone(title, done: $0.done, blocked: $0.blocked, note: $0.note) } ?? GoalMilestone(title) }
            }
        }
    }

    public func remove(_ id: String) async throws {
        guard let goal = try await self.goal(id) else { throw GoalError("No goal \(id).") }
        try await writer.shieldedWrite { db in try db.execute(sql: "DELETE FROM goals WHERE id = ?", arguments: [id]) }
        if let routine = goal.routineID, try await routines.routine(routine) != nil { try await removeRoutine(routine) }
        if let work = try await workRoutine(of: id) { try await removeRoutine(work.id) }
        NotificationCenter.default.post(name: .rickGoalsChanged, object: nil)
    }

    /// Marks one step by its number (from 1) or words of its title: finished, blocked or open again, with a line saying what happened. A step that is finished is never blocked.
    /// Only a step changes; the plan itself is changed through `propose`.
    public func markStep(_ id: String, _ name: String, as state: GoalStepState, note: String?, now: Date = .now) async throws -> Goal {
        try await change(id, now: now) { goal in
            guard goal.status == .active else { throw GoalError("That goal is not active.") }
            let wanted = name.trimmingCharacters(in: .whitespaces)
            guard let at = Int(wanted).map({ $0 - 1 }).flatMap({ goal.milestones.indices.contains($0) ? $0 : nil }) ?? goal.milestones.firstIndex(where: { $0.title.localizedCaseInsensitiveContains(wanted) }) else {
                throw GoalError("No step matches “\(wanted)”.")
            }
            goal.milestones[at].done = state == .done
            goal.milestones[at].blocked = state == .blocked
            goal.milestones[at].note = note.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNote)) }.flatMap { $0.isEmpty ? nil : $0 }
            goal.checkedAt = now
        }
    }

    /// The routine that does work toward a goal, nil when it has none. O(R) over the live routines, at most `RoutineStore.maxRoutines` of them.
    public func workRoutine(of id: String) async throws -> Routine? {
        try await routines.list(promptsOnly: true).first { $0.options.goalID == id }
    }

    /// Makes the goal own a routine that advances it by one step each time it runs, replacing its schedule when it has one. The runs may mark steps done or blocked and propose plan changes; the plan is never rewritten.
    /// They start only while the person is idle and outside quiet hours (the scheduler's goal gate). The routine is allowed to record its own step marks and proposals.
    @discardableResult
    public func startWork(_ id: String, schedule: RoutineSchedule, now: Date = .now, system: TimeZone = .autoupdatingCurrent) async throws -> Routine {
        guard let goal = try await self.goal(id), goal.status == .active else { throw GoalError("Only an active goal can have work scheduled.") }
        var options = RoutineOptions(notify: .worthIt, minutes: GoalWork.minutes, goalID: id)
        options.retries = 1
        let draft = RoutineDraft(name: String(localized: "Work on: \(goal.title)", bundle: .module, comment: "Name of the routine that advances a goal; the argument is the goal").clipped(characters: RoutineStore.maxName),
                                 prompt: GoalWork.prompt(for: goal), schedule: schedule, missed: .skip, options: options)
        let routine: Routine
        if let existing = try await workRoutine(of: id) { routine = try await routines.update(existing.id, draft, enabled: true, now: now, system: system) }
        else { routine = try await routines.add(draft, now: now, system: system) }
        let grants = ["step", "update"].map { ApprovalGrant(tool: "goals", action: $0, ceiling: .reversibleWrite, lifetime: .thisRoutine(routine.id), createdAt: now, source: "creation") }
        try await routines.grant(routine.id, grants, now: now)
        return routine
    }

    /// The goals that have a work routine, from one read of the live routines.
    public func workingGoals() async throws -> Set<String> {
        Set(try await routines.list(promptsOnly: true).compactMap(\.options.goalID))
    }

    public func stopWork(_ id: String) async throws {
        if let work = try await workRoutine(of: id) { try await removeRoutine(work.id) }
    }

    /// A finished or dropped goal has no more work to do and a paused one waits, so its work routine follows the goal's status.
    private func reconcileWork(_ goal: Goal) async throws {
        guard let work = try await workRoutine(of: goal.id) else { return }
        switch goal.status {
        case .done, .dropped: try await removeRoutine(work.id)
        case .paused: if work.enabled { try await routines.setEnabled(work.id, false) }
        case .active: break
        }
    }

    // MARK: rows

    private func change(_ id: String, now: Date, _ edit: @Sendable (inout Goal) throws -> Void) async throws -> Goal {
        guard var goal = try await self.goal(id) else { throw GoalError("No goal \(id).") }
        try edit(&goal)
        goal.updatedAt = now
        goal.routineID = try await reconcile(goal, now: now)
        try await reconcileWork(goal)
        return try await store(goal)
    }

    private func store(_ goal: Goal) async throws -> Goal {
        try await writer.shieldedWrite { db in try Self.save(goal, in: db) }
        NotificationCenter.default.post(name: .rickGoalsChanged, object: nil)
        return goal
    }

    /// Makes the check-in reminder match the goal and returns its id: one exists while the goal is active with a cadence, none otherwise. A reminder already right is left alone, so a milestone tick does not touch it.
    private func reconcile(_ goal: Goal, now: Date) async throws -> String? {
        var existing: Routine?
        if let id = goal.routineID { existing = try await routines.routine(id) }
        guard goal.status == .active, goal.cadence != .none else {
            if let existing { try await removeRoutine(existing.id) }
            return nil
        }
        let draft = Self.checkInDraft(for: goal)
        guard let current = existing, current.isLive else { return try await routines.add(draft, now: now).id }
        if current.name != draft.name || current.prompt != draft.prompt || current.schedule != draft.schedule || !current.enabled {
            _ = try await routines.update(current.id, draft, enabled: true, now: now)
        }
        return current.id
    }

    private static func checkInDraft(for goal: Goal) -> RoutineDraft {
        let weekdays = goal.cadence == .weekly ? [1] : []
        return RoutineDraft(name: String(localized: "Goal check-in: \(goal.title)", bundle: .module, comment: "Title of the reminder that asks how a goal is going; the argument is the goal"),
                            prompt: String(localized: "How is “\(goal.title)” going? Tell Rick what moved and it will update the goal.", bundle: .module, comment: "Body of a goal check-in reminder; the argument is the goal"),
                            schedule: .daily(hour: checkInHour, minute: 0, weekdays: weekdays), action: .remind)
    }

    private static func title(_ text: String) throws -> String {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.fits(characters: maxTitle), !title.contains(where: \.isNewline) else { throw GoalError("A goal title takes 1 to \(maxTitle) characters on one line.") }
        return title
    }

    private static func why(_ text: String?) throws -> String? {
        guard let why = text?.trimmingCharacters(in: .whitespacesAndNewlines), !why.isEmpty else { return nil }
        guard why.fits(characters: maxWhy) else { throw GoalError("A goal's why takes up to \(maxWhy) characters.") }
        return why
    }

    private static func milestones(_ titles: [String]) throws -> [String] {
        let steps = titles.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard steps.count <= maxMilestones, steps.allSatisfy({ $0.fits(characters: maxMilestone) && !$0.contains(where: \.isNewline) }) else {
            throw GoalError("A goal takes up to \(maxMilestones) steps of up to \(maxMilestone) characters each.")
        }
        return steps
    }

    private static let columns = ["title", "why", "target_at", "status", "progress", "milestones_json", "cadence", "routine_id", "links_json", "proposal_json", "checked_at", "check_note", "created_at", "updated_at"]

    /// An upsert, so a new goal fires the insert trigger and an edit the update trigger.
    private static func save(_ goal: Goal, in db: Database) throws {
        let values: [(any DatabaseValueConvertible)?] = [
            goal.id, goal.title, goal.why, goal.targetAt, goal.status.rawValue, goal.manualProgress, try encoded(goal.milestones), goal.cadence.rawValue, goal.routineID, try encoded(goal.links),
            try goal.proposal.map { try encoded($0) }, goal.checkedAt, goal.checkNote, goal.createdAt, goal.updatedAt,
        ]
        try db.execute(sql: """
            INSERT INTO goals (id, \(columns.joined(separator: ", "))) VALUES (\(databaseQuestionMarks(count: columns.count + 1)))
            ON CONFLICT (id) DO UPDATE SET \(columns.map { "\($0) = excluded.\($0)" }.joined(separator: ", "))
            """, arguments: StatementArguments(values))
    }

    private static func encoded<T: Encodable>(_ value: T) throws -> String { String(decoding: try RoutineStore.encoder.encode(value), as: UTF8.self) }

    private static func fetch(_ db: Database, _ id: String) throws -> Goal? {
        try Row.fetchOne(db, sql: "SELECT * FROM goals WHERE id = ?", arguments: [id]).flatMap(readable)
    }

    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()

    /// A row that no longer decodes is skipped and logged, never fatal.
    private static func readable(_ row: Row) -> Goal? {
        func json<T: Decodable>(_ column: String, _ type: T.Type) -> T? { (row[column] as String?).flatMap { try? decoder.decode(type, from: Data($0.utf8)) } }
        guard let status = GoalStatus(rawValue: row["status"]) else {
            RickLog.error("Skipped unreadable goal \(row["id"] as String? ?? "?")")
            return nil
        }
        return Goal(id: row["id"], title: row["title"], why: row["why"], targetAt: row["target_at"], status: status, manualProgress: row["progress"], milestones: json("milestones_json", [GoalMilestone].self) ?? [],
                    cadence: GoalCadence(rawValue: row["cadence"]) ?? .none, routineID: row["routine_id"], links: json("links_json", [String].self) ?? [], proposal: json("proposal_json", GoalProposal.self),
                    checkedAt: row["checked_at"], checkNote: row["check_note"], createdAt: row["created_at"], updatedAt: row["updated_at"])
    }
}


/// What a goal's routine tells the model to do each run.
public enum GoalWork {
    /// A run's time limit in minutes: one step, not a long job.
    public static let minutes = 8

    /// The routine's own prompt: it names the goal, and each run reads the goal fresh through the tool.
    static func prompt(for goal: Goal) -> String {
        "Advance the goal \"\(goal.title)\" (id \(goal.id)) by exactly one step, then stop."
    }

    /// What a run is told about how to treat the goal, added to its brief.
    public static func brief(_ id: String) -> String {
        "This routine advances goal \(id). Read it with the goals tool (list). Work on the first step that is not done and not blocked, and do only that one step, using the tools you have. "
            + "Then record it with goals step: state done when it is finished, blocked when something outside it stops it, with a note of one line saying what happened. "
            + "If the plan itself looks wrong, say so with goals update, which only proposes a change for the person to accept; never rewrite the steps yourself. "
            + "If every step is done or blocked, say so in your reply and change nothing."
    }
}
