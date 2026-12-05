import Foundation
import GRDB
import RChat
import RCore
import RHome
import RStore
import RSync
#if canImport(UIKit)
import UIKit
#endif

public enum MacWorkError: Error, Equatable, LocalizedError {
    /// The prompt was answered, expired or removed before this decision was written.
    case approvalNotPending
    /// A Mac claimed the request, or it ended, before it could be taken back.
    case alreadyTaken
    public var errorDescription: String? {
        switch self {
        case .approvalNotPending: "That approval is no longer waiting."
        case .alreadyTaken: "Your Mac already took this task, so it stays there."
        }
    }
}

/// The phone side of the work protocol (D2, D8): creates and cancels tasks, answers approvals, and reads everything back from the synced tables.
/// It never talks to a Mac. A task is only ever `requested` here until a Mac's claim record arrives.
public final class MacWorkClient: MacWorking {
    private static let goalMax = 16_384
    private let sync: any Syncing
    private let database: RickDatabase
    private let now: @Sendable () -> Date
    private let polling: Polling

    /// `deviceID` is part of the wiring contract; the phone's identity travels in the synced rows, so the client has no use for it.
    public init(sync: any Syncing, database: RickDatabase, deviceID: String, now: @escaping @Sendable () -> Date = { .now }) {
        self.sync = sync; self.database = database; self.now = now
        polling = Polling(sync: sync, database: database)
    }

    public func request(goal: String, doneWhen: String?, conversation: String) async throws -> TaskID {
        let id = UUID().uuidString, stamp = now()
        let brief = MacStepMapper.clip(goal, Self.goalMax)
        let title = MacStepMapper.clip(BackgroundSummary.title(of: brief), WorkLimits.titleMax)
        let done = doneWhen.map { MacStepMapper.clip($0, WorkLimits.detailMax) }
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "INSERT INTO mac_task (id, origin, conversation, goal, done_when, title, state, created_at, updated_at) VALUES (?, 'phone', ?, ?, ?, ?, 'requested', ?, ?)",
                           arguments: [id, conversation, brief, done, title, stamp, stamp])
        }
        await sync.enqueue([SyncKey(.macTask, SyncName.task(id))])
        await polling.kick()
        return id
    }

    public func cancel(_ task: TaskID) async throws {
        let changed = try await database.writer.mappedWrite { db -> Bool in
            try db.execute(sql: "UPDATE mac_task SET cancel_requested = 1 WHERE id = ? AND cancel_requested = 0 AND state NOT IN ('done', 'failed', 'cancelled')", arguments: [task])
            return db.changesCount == 1
        }
        guard changed else { return }
        await sync.enqueue([SyncKey(.macTask, SyncName.task(task))])
        await polling.kick()
    }

    /// Cancels a request no Mac has claimed and returns its brief, for the phone to run itself. A Mac that wakes later closes it unrun, because the cancel reaches it before any claim.
    /// Throws `alreadyTaken` once a Mac holds it or it ended, since running it here too would do the work twice.
    public func cancelAndReturn(_ task: TaskID) async throws -> String {
        let goal = try await database.writer.mappedWrite { db -> String? in
            try db.execute(sql: "UPDATE mac_task SET cancel_requested = 1 WHERE id = ? AND state = 'requested' AND claimed_by IS NULL AND cancel_requested = 0", arguments: [task])
            return db.changesCount == 1 ? try String.fetchOne(db, sql: "SELECT goal FROM mac_task WHERE id = ?", arguments: [task]) : nil
        }
        guard let goal else { throw MacWorkError.alreadyTaken }
        await sync.enqueue([SyncKey(.macTask, SyncName.task(task))])
        await polling.kick()
        return goal
    }

    public func decide(_ approval: String, _ decision: ApprovalDecision, holdMs: Int) async throws {
        let stamp = now()
        let pending = try await database.writer.mappedWrite { db -> Bool in
            try db.execute(sql: "UPDATE approval_prompt SET decision = ?, hold_ms = ?, decided_at = ? WHERE id = ? AND state = 'pending' AND decision IS NULL AND expires_at > ?",
                           arguments: [decision.rawValue, holdMs, stamp, approval, stamp])
            return db.changesCount == 1
        }
        guard pending else { throw MacWorkError.approvalNotPending }
        await sync.enqueue([SyncKey(.approvalDecision, SyncName.decision(approval))])
        await polling.kick()
    }

    public func setPreference(mac: String, stayReachable: Bool?, lidAwake: Bool?, awakeUntil: Date? = nil) async throws {
        let edited = now()
        try await database.writer.mappedWrite { db in
            let pending = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [MacPreferenceDraft.stateKey(mac)]).flatMap { try? JSONDecoder().decode(MacPreferenceDraft.self, from: $0) }
            let draft = MacPreferenceDraft(stayReachable: stayReachable ?? pending?.stayReachable, lidAwake: lidAwake ?? pending?.lidAwake, awakeUntil: awakeUntil ?? pending?.awakeUntil.flatMap { $0 > edited ? $0 : nil }, editedAt: edited)
            try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [MacPreferenceDraft.stateKey(mac), try JSONEncoder().encode(draft)])
        }
        await sync.enqueue([SyncKey(.macPreference, SyncName.macPreference(device: mac))])
    }

    /// Keeps the newest choice per item for `mac`, dropping those past `WorkLimits.connectionRequestWindow`, so the draft stays small. O(items).
    public func setConnection(mac: String, kind: ConnectionKind, id: String, enabled: Bool) async throws {
        let edited = now()
        try await database.writer.mappedWrite { db in
            var draft = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [ConnectionsRequestDraft.stateKey(mac)]).flatMap { try? JSONDecoder().decode(ConnectionsRequestDraft.self, from: $0) } ?? ConnectionsRequestDraft()
            draft = draft.fresh(at: edited)
            draft.set(kind, id, enabled: enabled, at: edited)
            try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [ConnectionsRequestDraft.stateKey(mac), try JSONEncoder().encode(draft)])
        }
        await sync.enqueue([SyncKey(.connectionsRequest, SyncName.connectionsRequest(device: mac))])
    }

    /// One value on subscribe and one per change of a stored snapshot. A snapshot this build cannot read is left out. Decoding runs off the main actor.
    public func connections() -> AsyncStream<[String: ConnectionsSnapshot]> {
        let database = database
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let reader = Task {
                let stored = ValueObservation.tracking { db in
                    try Row.fetchAll(db, sql: "SELECT device, payload FROM mac_connections").reduce(into: [String: Data]()) { $0[$1["device"]] = $1["payload"] }
                }.removeDuplicates()
                do {
                    for try await payloads in stored.values(in: database.reader) {
                        continuation.yield(payloads.compactMapValues { try? JSONDecoder().decode(ConnectionsSnapshot.self, from: $0) })
                    }
                } catch {
                    RickLog.error("The Connections observation stopped: \(RickLog.kind(error), privacy: .public)")
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    /// The newest `limit` steps, oldest first. Primary key range scan, O(log S + limit).
    public func steps(of task: TaskID, limit: Int) async -> [MacStepView] {
        let rows = (try? await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT n, kind, title, detail, status, ms FROM mac_step WHERE task_id = ? ORDER BY n DESC LIMIT ?", arguments: [task, max(limit, 0)]).map { row in
                MacStepView(taskID: task, n: row["n"], kind: MacStepView.Kind(rawValue: row["kind"]) ?? .tool, title: row["title"], detail: row["detail"],
                            status: MacStepView.Status(rawValue: row["status"]) ?? .ok, ms: row["ms"])
            }
        }) ?? []
        return rows.reversed()
    }

    /// One value on subscribe and one per commit that touches the work tables, newest wins. Reads run on the database's reader queue, never the main actor.
    public func snapshots() -> AsyncStream<MacWorkSnapshot> {
        let (database, now, polling) = (database, now, polling)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let (signals, trigger) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            trigger.yield()
            let observation = DatabaseRegionObservation(tracking: Table("mac_task").all(), Table("approval_prompt").all(), Table("presence").all())
            let cancellable = observation.start(in: database.writer, onError: { RickLog.error("The Mac work observation stopped: \(RickLog.kind($0), privacy: .public)") }, onChange: { _ in trigger.yield() })
            let reader = Task {
                let reports = ReportWriter(database: database)
                var last: MacWorkSnapshot?
                for await _ in signals {
                    if let snapshot = try? await database.reader.read({ try Self.snapshot($0, now: now()) }) {
                        // A heartbeat only moves a live Mac's last-seen time, which nothing shows while the Mac is awake.
                        let steady = snapshot.ignoringHeartbeats
                        guard steady != last else { continue }
                        last = steady
                        continuation.yield(snapshot)
                    }
                    await reports.run()
                    await polling.kick()
                }
            }
            continuation.onTermination = { _ in cancellable.cancel(); trigger.finish(); reader.cancel() }
        }
    }

    public func setLiveInterest(_ on: Bool) async { await polling.setInterest(on) }

    // MARK: reading

    /// The 60 newest tasks plus every request still waiting for a Mac, newest first, at most 120; and 50 approvals. A waiting request never drops out, so its card keeps offering to run it here.
    /// A report is cut to `WorkLimits.reportShown`; each approval finds its task by two index lookups.
    private static func snapshot(_ db: Database, now: Date) throws -> MacWorkSnapshot {
        let every = try Row.fetchAll(db, sql: "SELECT * FROM presence WHERE platform = 'mac' ORDER BY name").map { presence($0, now: now) }
        // A reinstalled Mac leaves its old rows behind in iCloud, so only the newest row of a name is listed; a task an old row holds still finds its name and its away state.
        let macs = Dictionary(grouping: every, by: \.name).values.compactMap { $0.max { $0.lastSeen < $1.lastSeen } }.sorted { $0.name < $1.name }
        let names = Dictionary(every.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let away = Set(every.filter(\.isAway).map(\.id))
        let anyAwake = macs.contains { !$0.isAway }
        let tasks = try Row.fetchAll(db, sql: """
            SELECT id, origin, conversation, goal, done_when, title, state, claimed_by, progress, substr(report, 1, \(WorkLimits.reportShown)) AS report, outcome, step_count, cancel_requested, created_at, updated_at
            FROM mac_task WHERE state = 'requested' OR rowid IN (SELECT rowid FROM mac_task ORDER BY updated_at DESC LIMIT 60) ORDER BY updated_at DESC LIMIT 120
            """).map { row -> MacTaskView in
            let raw = MacTaskState(rawValue: row["state"]) ?? .requested
            let holder: String? = row["claimed_by"]
            let goal: String = row["goal"]
            // A Mac that went away mid-task has not failed it: the task waits for that Mac.
            let waiting = holder.map { away.contains($0) } == true && !raw.isTerminal && raw != .requested
            return MacTaskView(id: row["id"], origin: row["origin"], conversation: row["conversation"], title: (row["title"] as String?).flatMap { $0.isEmpty ? nil : $0 } ?? BackgroundSummary.title(of: goal),
                               goal: goal, doneWhen: row["done_when"], state: waiting ? .waiting : raw, progress: row["progress"], report: row["report"], outcome: row["outcome"],
                               stepCount: row["step_count"], cancelRequested: row["cancel_requested"], deviceName: holder.flatMap { names[$0] }, createdAt: row["created_at"], updatedAt: row["updated_at"],
                               queued: raw == .requested && !macs.isEmpty && !anyAwake)
        }
        let approvals = try Row.fetchAll(db, sql: """
            SELECT a.*, t.id AS task_key, t.title AS task_title FROM approval_prompt a LEFT JOIN mac_task t
                ON t.rowid = COALESCE((SELECT rowid FROM mac_task WHERE id = a.task_id), (SELECT rowid FROM mac_task WHERE engine_task = a.task_id))
            ORDER BY a.created_at DESC LIMIT 50
            """).map { row -> ApprovalView in
            let stored = ApprovalState(rawValue: row["state"]) ?? .pending
            let expires: Date = row["expires_at"]
            return ApprovalView(id: row["id"], taskID: (row["task_key"] as String?) ?? row["task_id"], taskTitle: row["task_title"], tool: row["tool"], action: row["action"], summary: row["summary"],
                                truncated: row["truncated"], risk: Risk(rawValue: row["risk"]) ?? .externalEffect, shownRisk: (row["shown_risk"] as String?).flatMap { Risk(rawValue: $0) },
                                deviceName: row["device_name"], expiresAt: expires, createdAt: row["created_at"], state: stored == .pending && expires <= now ? .expired : stored,
                                decidedBy: row["decided_by"], decidedAt: row["decided_at"], scopes: ApprovalScopes.decode(row["scopes"]), askEveryTime: row["ask_every_time"] ?? false)
        }
        return MacWorkSnapshot(tasks: tasks, approvals: approvals, macs: macs)
    }

    /// D6, derived from the latest record and the clock alone.
    private static func presence(_ row: Row, now: Date) -> MacPresenceView {
        let beat: Date = row["heartbeat_at"]
        let holding: Bool = row["holding"] ?? false
        let state: String = row["state"], plugged: Bool? = row["plugged"], lowPower: Bool = row["low_power"] ?? false
        let silence = now.timeIntervalSince(beat)
        let shown: MacPresenceView.State
        if state == "quit" { shown = .notRunning }
        else if state == "sleeping" || silence > (holding ? WorkLimits.staleWhileHolding : WorkLimits.staleOtherwise) { shown = .asleep(lastSeen: beat) }
        else if lowPower && plugged != true { shown = .lowPower }
        else if plugged == false { shown = .onBattery }
        else { shown = .online }
        return MacPresenceView(id: row["device"], name: row["name"], state: shown, plugged: plugged, holding: holding, lidHelperReady: row["lid_helper"] ?? false,
                               stayReachable: row["stay_reachable"] ?? false, lidAwake: row["lid_awake"] ?? false, lidWanted: row["lid_wanted"] ?? false,
                               holdRelease: (row["hold_release"] as String?).flatMap(HoldRelease.init(rawValue:)), holdReason: row["hold_reason"], holdUntil: row["hold_until"],
                               learnedThrough: row["learned_through"], activeTaskTitle: row["active_task"], lastSeen: beat)
    }
}

private extension MacWorkSnapshot {
    var ignoringHeartbeats: MacWorkSnapshot {
        var steady = self
        for index in steady.macs.indices where !steady.macs[index].isAway { steady.macs[index].lastSeen = .distantPast }
        return steady
    }
}

private extension MacPresenceView {
    /// Asleep or not running: a task that Mac holds waits for it.
    var isAway: Bool {
        switch state {
        case .asleep, .notRunning: true
        default: false
        }
    }
}

/// Puts a finished task's report into its chat once (D8): `report-<taskId>` is the message id, so repeating the pass writes nothing.
private struct ReportWriter {
    let database: RickDatabase

    func run() async {
        let due = (try? await database.reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.goal, t.state, t.report, t.progress, t.conversation FROM mac_task t JOIN segment s ON s.id = t.conversation
                WHERE t.origin = 'phone' AND t.state IN ('done', 'failed', 'cancelled') AND NOT EXISTS (SELECT 1 FROM message m WHERE m.id = 'report-' || t.id)
                ORDER BY t.updated_at LIMIT 20
                """).map { row -> (task: String, segment: String, step: ToolStep) in
                let state: String = row["state"]
                let title: String = (row["title"] as String?).flatMap { $0.isEmpty ? nil : $0 } ?? BackgroundSummary.title(of: row["goal"])
                let report: String? = row["report"]
                let text = (report?.isEmpty == false ? report : nil) ?? row["progress"] as String
                let task: String = row["id"]
                return (task, row["conversation"], ToolStep(id: ToolStep.reportPrefix + task, name: "mac", argument: title, status: state == "done" ? .done : state == "failed" ? .failed : .cancelled, result: text))
            }
        }) ?? []
        guard !due.isEmpty else { return }
        let sessions = SessionManager(database: database)
        for item in due { _ = try? await sessions.append(role: .assistant, content: [.tool(item.step)], status: .complete, to: item.segment, id: "report-" + item.task) }
    }
}

/// Foreground polling while a Mac task or approval is live (D2 numbers in `WorkLimits.phonePoll`). Nothing runs otherwise: there is no timer until `kick` finds live work.
private actor Polling {
    private let sync: any Syncing
    private let database: RickDatabase
    private var interested = false
    private var foreground = true
    private var loop: Task<Void, Never>?
    #if canImport(UIKit)
    private var observers: [any NSObjectProtocol] = []
    #endif

    init(sync: any Syncing, database: RickDatabase) {
        self.sync = sync; self.database = database
    }

    func setInterest(_ on: Bool) async {
        interested = on
        if on {
            await observeApp()
            await kick()
        } else {
            stop()
        }
    }

    /// Starts the loop when the screen shows live work, the app is foreground and something is live. Safe to call on every change.
    func kick() async {
        guard interested, foreground, loop == nil, await hasLiveWork(), interested, foreground, loop == nil else { return }
        loop = Task { await self.run() }
    }

    private func stop() {
        loop?.cancel()
        loop = nil
    }

    private func setForeground(_ on: Bool) async {
        foreground = on
        if on { await kick() } else { stop() }
    }

    private func observeApp() async {
        #if canImport(UIKit)
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in Task { await self?.setForeground(false) } },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in Task { await self?.setForeground(true) } },
        ]
        #endif
    }

    private func hasLiveWork() async -> Bool {
        (try? await database.reader.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM mac_task WHERE state NOT IN ('done', 'failed', 'cancelled')) OR EXISTS (SELECT 1 FROM approval_prompt WHERE state = 'pending')
                """)
        }) == true
    }

    /// Changes in the work tables, as four cheap aggregates over small tables.
    private func fingerprint() async -> [Int] {
        (try? await database.reader.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM mac_task), CAST(COALESCE((SELECT MAX(julianday(updated_at)) * 86400000 FROM mac_task), 0) AS INTEGER), COALESCE((SELECT SUM(step_count) FROM mac_task), 0),
                       (SELECT COUNT(*) FROM approval_prompt WHERE state = 'pending')
                """)
            return row.map { found in (0..<4).map { found[$0] as Int? ?? 0 } } ?? []
        }) ?? []
    }

    /// 5, 8, 12, 20 s: one step slower after every 3 fetches that changed nothing, back to the start on a change. Doubled in Low Power Mode. Ends after 10 idle minutes or when nothing is live.
    private func run() async {
        let started = Date.now
        var seen = await fingerprint(), changedAt = started, quiet = 0
        while !Task.isCancelled {
            let steps = WorkLimits.phonePoll
            let base = steps[min(quiet / 3, steps.count - 1)]
            try? await Task.sleep(for: ProcessInfo.processInfo.isLowPowerModeEnabled ? base * 2 : base, tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            await sync.fetchNow(.poll)
            let current = await fingerprint()
            if current != seen { seen = current; changedAt = .now; quiet = 0 } else { quiet += 1 }
            guard Date.now.timeIntervalSince(changedAt) < Self.idleLimit, await hasLiveWork() else { loop = nil; return }
        }
    }

    private static let idleLimit: TimeInterval = 600
}
