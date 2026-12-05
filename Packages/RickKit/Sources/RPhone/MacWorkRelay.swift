import Foundation
import GRDB
import RChat
import RCore
import RStore
import RSync
import RTurn

/// The Mac side of the phone work protocol (D2, D3): claims a requested task, runs it through the engine, and writes its steps back, coalesced.
/// The engine stays the only authority. The relay reaches it through `TaskDelegating`, `TaskStoring` and an event subscription, never through the engine target.
public actor MacWorkRelay: SyncChangeSink, PhoneTaskLookup {
    private struct TaskRow: Sendable {
        var origin: String, goal: String
        var doneWhen: String?, claimedBy: String?, engineTask: String?
        var state: MacTaskState
        var cancelRequested: Bool
        var createdAt: Date
        var stepCount: Int
    }

    /// One followed task. `dirty` holds steps not yet written; a step changed twice inside a window is one entry.
    private struct Live {
        let engine: TaskID
        var mapper: MacStepMapper
        var dirty: [Int: MacStepRow] = [:]
        var progress: String?
        var lastSeq: UInt64 = 0
        var statusDirty = false
        var urgent = false
        var timer: Task<Void, Never>?
        var follower: Task<Void, Never>?
    }

    private static let terminal = "('done', 'failed', 'cancelled')"
    private static let expired = "Expired while your Mac was asleep"
    /// An iPhone that wrote its presence this recently is in use, so this Mac keeps asking for changes (a push can lag or never arrive).
    private static let phoneActive: TimeInterval = 600

    private let sync: any Syncing
    private let database: RickDatabase
    private let delegate: any TaskDelegating
    private let tasks: any TaskStoring
    private let engineEvents: @Sendable (TaskID, UInt64) async throws -> EventSubscription
    private let device: MacDeviceInfo
    /// Whether the owner wants finished and failed tasks announced on the iPhone (`phone.send_summaries`).
    private let summaries: @Sendable () async -> Bool
    private let now: @Sendable () -> Date
    private var live: [TaskID: Live] = [:]
    private var claiming: Set<TaskID> = []
    private var stopping: Set<TaskID> = []
    private var poller: Task<Void, Never>?
    private var projector: Task<Void, Never>?
    private var emptyPolls = 0

    /// `approver` is accepted for the D1 wiring; answering approvals is `PhoneApprovals`' job, so the relay holds no reference to it.
    public init(sync: any Syncing, database: RickDatabase, delegate: any TaskDelegating, tasks: any TaskStoring, engineEvents: @escaping @Sendable (TaskID, UInt64) async throws -> EventSubscription,
                approver: Approver, device: MacDeviceInfo, summaries: @escaping @Sendable () async -> Bool = { true }, now: @escaping @Sendable () -> Date = { .now }) {
        self.sync = sync; self.database = database; self.delegate = delegate; self.tasks = tasks; self.engineEvents = engineEvents; self.device = device; self.summaries = summaries; self.now = now
    }

    public func start() async {
        await sync.addSink(OffCallback(relay: self))
        await recover()
        await scan()
        await project()
    }

    /// Stops following; nothing is written. A task the engine still runs is picked up again by `start`.
    public func stop() {
        for task in live.values { task.timer?.cancel(); task.follower?.cancel() }
        live = [:]
        poller?.cancel()
        poller = nil
        projector?.cancel()
        projector = nil
    }

    public func owns(_ task: TaskID) async -> Bool {
        (try? await database.reader.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM mac_task WHERE engine_task = ? AND origin = 'phone')", arguments: [task]) }) ?? false
    }

    /// The engine awaits its delegate's sinks, and claiming a request flushes through that same engine: run inline, that waits on itself. The relay's work starts on its own task instead.
    private struct OffCallback: SyncChangeSink {
        let relay: MacWorkRelay
        func synced(_ keys: Set<SyncKey>) async { Task.detached { await relay.synced(keys) } }
    }

    public func synced(_ keys: Set<SyncKey>) async {
        let ids = keys.filter { $0.type == .macTask }.map { String($0.name.dropFirst("task-".count)) }
        let phoneSeen = keys.contains { $0.type == .presence }
        guard !ids.isEmpty || phoneSeen else { return }
        emptyPolls = 0
        for id in ids { await handle(id) }
        if phoneSeen { await project() }
        await refreshPolling()
    }

    // MARK: requests

    /// Retries what a lost connection left behind: every request still waiting for a claim.
    private func scan() async {
        let ids = (try? await database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM mac_task WHERE origin = 'phone' AND state = 'requested' AND claimed_by IS NULL ORDER BY created_at")
        }) ?? []
        for id in ids { await handle(id) }
        await refreshPolling()
    }

    private func handle(_ id: TaskID) async {
        guard let row = await read(id), row.origin == "phone" else { return }
        switch row.state {
        case .requested where row.claimedBy == nil:
            if row.cancelRequested || now().timeIntervalSince(row.createdAt) > WorkLimits.queueExpiry {
                await close(id, state: .cancelled, progress: row.cancelRequested ? "" : Self.expired)
            } else {
                await claim(id, row)
            }
        case let state where !state.isTerminal && row.claimedBy == device.id && row.cancelRequested:
            guard let engine = row.engineTask else {
                if !claiming.contains(id) { await close(id, state: .cancelled, progress: "") }
                return
            }
            guard stopping.insert(id).inserted else { return }
            do { try await delegate.stop(engine) } catch { stopping.remove(id) }
        default:
            break
        }
    }

    /// Compare-and-swap (D2): the engine task starts only after CloudKit says this Mac's claim is the one that saved.
    private func claim(_ id: TaskID, _ row: TaskRow) async {
        guard claiming.insert(id).inserted else { return }
        defer { claiming.remove(id) }
        let me = device.id, stamp = now()
        let held = (try? await database.writer.mappedWrite { db -> Bool in
            try db.execute(sql: "UPDATE mac_task SET state = 'claimed', claimed_by = ?, updated_at = ? WHERE id = ? AND state = 'requested' AND claimed_by IS NULL", arguments: [me, stamp, id])
            return db.changesCount == 1
        }) ?? false
        guard held else { return }
        let key = SyncKey(.macTask, SyncName.task(id))
        await sync.enqueue([key])
        guard await sync.flush([key])[key] == .saved else {
            try? await database.writer.mappedWrite { db in
                try db.execute(sql: "UPDATE mac_task SET state = 'requested', claimed_by = NULL WHERE id = ? AND claimed_by = ? AND engine_task IS NULL", arguments: [id, me])
            }
            await sync.fetchNow(.push)
            return
        }
        let brief = row.doneWhen.map { "\(row.goal)\n\nDone when: \($0)" } ?? row.goal
        do {
            // The phone's words are not the person's typed words on this Mac: a phone-written brief must not widen the workspace or skip approval prompts.
            let summary = try await delegate.start(brief: brief, userWords: "", history: [], from: nil)
            let title = summary.title, engine = summary.id
            try? await database.writer.mappedWrite { db in
                try db.execute(sql: "UPDATE mac_task SET engine_task = ?, title = COALESCE(NULLIF(title, ''), ?), updated_at = ? WHERE id = ?", arguments: [engine, title, stamp, id])
            }
            await sync.enqueue([key])
            await follow(id, engine: engine, stepCount: 0)
            await handle(id)
        } catch {
            await close(id, state: .failed, progress: error.localizedDescription, outcome: TaskOutcome.failed.rawValue)
        }
    }

    /// Ends a task the engine never ran, or lost, with a state of the relay's own.
    private func close(_ id: TaskID, state: MacTaskState, progress: String, outcome: String? = nil) async {
        let stamp = now()
        try? await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE mac_task SET state = ?, progress = ?, outcome = ?, updated_at = ? WHERE id = ? AND state NOT IN \(Self.terminal)", arguments: [state.rawValue, progress, outcome, stamp, id])
        }
        let key = SyncKey(.macTask, SyncName.task(id))
        await sync.enqueue([key])
        _ = await sync.flush([key])
    }

    /// A restart: every task this Mac claimed and has not finished is followed again from its stored cursor, or ended as interrupted when the engine lost it.
    private func recover() async {
        let me = device.id
        let rows = (try? await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT id, engine_task, step_count FROM mac_task WHERE claimed_by = ? AND origin = 'phone' AND state NOT IN \(Self.terminal)", arguments: [me]).map { (id: $0["id"] as String, engine: $0["engine_task"] as String?, steps: $0["step_count"] as Int) }
        }) ?? []
        for (id, engine, steps) in rows {
            if let engine, (try? await tasks.task(engine)) != nil {
                await follow(id, engine: engine, stepCount: steps, resuming: true)
            } else {
                await close(id, state: .failed, progress: "Rick restarted before this task began.", outcome: TaskOutcome.interrupted.rawValue)
            }
        }
    }

    // MARK: following the engine

    private func follow(_ id: TaskID, engine: TaskID, stepCount: Int, resuming: Bool = false) async {
        var task = Live(engine: engine, mapper: MacStepMapper(resumingAt: stepCount))
        task.statusDirty = resuming
        task.follower = Task { await self.run(id, engine: engine) }
        live[id] = task
        if resuming { arm(id) }
        await refreshPolling()
    }

    /// The subscription ends when the engine drops a slow consumer; the loop resubscribes from the stored cursor until the task is closed.
    private func run(_ id: TaskID, engine: TaskID) async {
        while !Task.isCancelled, live[id] != nil {
            let cursor = (try? await database.reader.read { db in try String.fetchOne(db, sql: "SELECT CAST(value AS TEXT) FROM sync_state WHERE key = ?", arguments: ["relay.cursor." + engine]) })
                .flatMap { UInt64($0) } ?? 0
            if let subscription = try? await engineEvents(engine, cursor) {
                for await envelope in subscription.events { await ingest(id, envelope) }
            }
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(1))
        }
    }

    private func ingest(_ id: TaskID, _ envelope: EventEnvelope) async {
        guard var task = live[id], envelope.seq > task.lastSeq else { return }
        task.lastSeq = envelope.seq
        let change = task.mapper.apply(envelope.event, at: envelope.at)
        for row in change.steps { task.dirty[row.n] = row }
        if let progress = change.progress { task.progress = progress }
        task.urgent = task.urgent || change.immediate
        switch envelope.event {
        case let .taskStatus(status, _), let .turnEnded(status, _):
            task.statusDirty = true
            task.urgent = task.urgent || status != .running
        case .question, .approvalRequested, .approvalResolved, .failed:
            task.statusDirty = true
        default:
            break
        }
        live[id] = task
        if task.urgent { await flush(id) } else if !task.dirty.isEmpty || task.statusDirty { arm(id) }
    }

    /// One trailing timer per task: it sleeps once after the first change and ends when the batch is written, so an idle task holds nothing.
    private func arm(_ id: TaskID) {
        guard live[id]?.timer == nil else { return }
        live[id]?.timer = Task {
            try? await Task.sleep(for: WorkLimits.stepCoalesce, tolerance: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self.flush(id, fromTimer: true)
        }
    }

    /// Whether a task that ended is announced on the phone. A watch run is not: its report reaches the person only through the watch's delivery rules. O(log n) on `agenda_runs_task`.
    private static func tellsPerson(task: TaskID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT NOT EXISTS (SELECT 1 FROM agenda_runs r JOIN agenda a ON a.id = r.item_id WHERE r.task_id = ? AND a.kind = 'watch')", arguments: [task]) ?? true
    }

    /// At most `stepsPerBatch` steps and one task record per call. What does not fit goes in the next window.
    private func flush(_ id: TaskID, fromTimer: Bool = false) async {
        guard var task = live[id] else { return }
        if !fromTimer { task.timer?.cancel() }
        task.timer = nil
        let rows = task.dirty.keys.sorted().prefix(WorkLimits.stepsPerBatch).compactMap { task.dirty.removeValue(forKey: $0) }
        let (engine, wantStatus, urgent, seq, count, drained) = (task.engine, task.statusDirty, task.urgent, task.lastSeq, task.mapper.count, task.dirty.isEmpty)
        let progress = task.progress
        task.statusDirty = false
        task.urgent = false
        live[id] = task
        let record = wantStatus ? (try? await tasks.task(engine)) : nil
        let state = record.map { MacTaskState(engine: $0.status, outcome: $0.outcome) }
        let finished = state?.isTerminal == true
        let shownProgress = record.map { MacStepMapper.clip(Redaction.redact($0.progress), WorkLimits.progressMax) } ?? progress
        let report = finished ? record.map { MacStepMapper.clip(Redaction.redact(String($0.report.prefix(WorkLimits.reportMax * 2))), WorkLimits.reportMax) } : nil
        let outcome = finished ? record?.outcome?.rawValue : nil
        let suggested = finished ? TaskReplies.shared.take(engine) : []
        let announces = finished ? await summaries() : false
        let stamp = now()
        let written = try? await database.writer.mappedWrite { db -> [SyncKey] in
            var keys: [SyncKey] = []
            for step in rows {
                try db.execute(sql: "INSERT OR REPLACE INTO mac_step (task_id, n, kind, title, detail, status, ms, at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                               arguments: [id, step.n, step.kind.rawValue, step.title, step.detail, step.status.rawValue, step.ms, step.at])
                keys.append(SyncKey(.macStep, SyncName.step(task: id, n: step.n)))
            }
            try db.execute(sql: """
                UPDATE mac_task SET step_count = ?, progress = COALESCE(?, progress), state = COALESCE(?, state), outcome = COALESCE(?, outcome), report = COALESCE(?, report), updated_at = ?
                WHERE id = ? AND state NOT IN \(Self.terminal)
                """, arguments: [count, shownProgress, state?.rawValue, outcome, report, stamp, id])
            guard db.changesCount > 0 else { return keys }
            keys.append(SyncKey(.macTask, SyncName.task(id)))
            if drained { try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: ["relay.cursor." + engine, Data(String(seq).utf8)]) }
            if announces, state == .done || state == .failed, try Self.tellsPerson(task: id, in: db) {
                let name = try String.fetchOne(db, sql: "SELECT title FROM mac_task WHERE id = ?", arguments: [id]) ?? ""
                keys.append(try WorkNotice(kind: state == .done ? .finished : .failed, title: MacStepMapper.clip(Redaction.redact(name), WorkLimits.titleMax), taskID: id, createdAt: stamp, replies: state == .done ? suggested : nil).stage(in: db))
            }
            return keys
        }
        if let written, !written.isEmpty {
            await sync.enqueue(written)
            if urgent || finished { _ = await sync.flush(written) }
        }
        if finished {
            live[id]?.follower?.cancel()
            live[id]?.timer?.cancel()
            live[id] = nil
            stopping.remove(id)
            await refreshPolling()
        } else if live[id]?.dirty.isEmpty == false {
            arm(id)
        }
    }

    // MARK: reading

    private func read(_ id: TaskID) async -> TaskRow? {
        try? await database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM mac_task WHERE id = ?", arguments: [id]).map {
                TaskRow(origin: $0["origin"], goal: $0["goal"], doneWhen: $0["done_when"], claimedBy: $0["claimed_by"], engineTask: $0["engine_task"],
                        state: MacTaskState(rawValue: $0["state"]) ?? .requested, cancelRequested: $0["cancel_requested"], createdAt: $0["created_at"], stepCount: $0["step_count"])
            }
        }
    }

    // MARK: polling

    /// Push notifications can lag or never arrive, so while a phone's task is queued or running, or a phone is in use, this Mac also asks for changes, slowly. Idle, there is no timer at all.
    private func refreshPolling() async {
        let me = device.id, recent = now().addingTimeInterval(-Self.phoneActive)
        let busy = (try? await database.reader.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM mac_task WHERE origin = 'phone' AND state NOT IN \(Self.terminal) AND (claimed_by IS NULL OR claimed_by = ?))
                    OR EXISTS (SELECT 1 FROM presence WHERE platform = 'ios' AND heartbeat_at > ?)
                """, arguments: [me, recent])
        }) ?? false
        if busy, poller == nil {
            emptyPolls = 0
            poller = Task { await self.pollLoop() }
        } else if !busy {
            poller?.cancel()
            poller = nil
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            let steps = WorkLimits.macActivePoll
            try? await Task.sleep(for: steps[min(emptyPolls / 3, steps.count - 1)], tolerance: .seconds(2))
            guard !Task.isCancelled else { return }
            emptyPolls += 1
            await sync.fetchNow(.poll)
            await scan()
            await project()
        }
    }

    // MARK: Mac tasks on the phone

    /// D1: while an iPhone has been seen in the last 14 days, the tasks this Mac's own task list shows (watch runs, crews, work started on the Mac) are written as `MacTask` rows too, so the phone's
    /// Activity page matches the Mac's. A task is written only when its `updated_at` moved. A Mac with no iPhone writes nothing. O(listed tasks + stored rows).
    /// A task on this Mac changed, an approval included, since a task waits on one as a status. The first change of a burst starts one wait, and a single `project` follows it, so a task that
    /// logs many events writes once. The projection keeps its own iPhone check.
    public func tasksChanged() {
        guard projector == nil else { return }
        projector = Task {
            try? await Task.sleep(for: WorkLimits.projectionSettle, tolerance: .milliseconds(200))
            guard !Task.isCancelled else { return }
            projector = nil
            await project()
        }
    }

    private func project() async {
        let stamp = now(), seen = stamp.addingTimeInterval(-WorkLimits.projectionPresenceWindow), me = device.id
        guard (try? await database.reader.read({ db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM presence WHERE platform = 'ios' AND heartbeat_at > ?)", arguments: [seen])
        })) == true, let records = try? await tasks.inbox(limit: 60) else { return }
        let week = stamp.addingTimeInterval(-7 * 86_400)
        let listed = records.filter { record in
            (TurnSource(origin: record.origin).reportsBack || record.inLedger) && (!MacTaskState(engine: record.status, outcome: record.outcome).isTerminal || record.updatedAt > week)
        }
        guard !listed.isEmpty else { return }
        let keys = try? await database.writer.mappedWrite { db -> [SyncKey] in
            let known = try Row.fetchAll(db, sql: "SELECT id, engine_task, origin, updated_at FROM mac_task")
            let phoneRuns = Set(known.compactMap { $0["origin"] as String == "phone" ? $0["engine_task"] as String? : nil })
            let stored = Dictionary(known.map { ($0["id"] as String, $0["updated_at"] as Date) }, uniquingKeysWith: { first, _ in first })
            var changed: [SyncKey] = []
            for record in listed where !phoneRuns.contains(record.id) && stored[record.id].map({ abs($0.timeIntervalSince(record.updatedAt)) >= 0.002 }) ?? true {
                let state = MacTaskState(engine: record.status, outcome: record.outcome)
                let goal = MacStepMapper.clip(Redaction.redact(String(record.goal.prefix(WorkLimits.summaryMax * 2))), WorkLimits.summaryMax)
                let title = MacStepMapper.clip(Redaction.redact(record.title ?? BackgroundSummary.title(of: record.goal)), WorkLimits.titleMax)
                let report = state.isTerminal ? MacStepMapper.clip(Redaction.redact(String(record.report.prefix(WorkLimits.reportMax * 2))), WorkLimits.reportMax) : nil
                let origin = record.origin == TaskRecord.crewOrigin ? "crew" : record.origin == "watch" ? "watch" : "mac"
                try db.execute(sql: """
                    INSERT INTO mac_task (id, origin, conversation, goal, done_when, title, state, claimed_by, engine_task, progress, report, outcome, step_count, cancel_requested, created_at, updated_at)
                    VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET origin = excluded.origin, goal = excluded.goal, done_when = excluded.done_when, title = excluded.title, state = excluded.state,
                        progress = excluded.progress, report = excluded.report, outcome = excluded.outcome, updated_at = excluded.updated_at
                    """, arguments: [record.id, origin, goal, record.doneWhen, title, state.rawValue, me, record.id, MacStepMapper.clip(Redaction.redact(record.progress), WorkLimits.progressMax), report,
                                     state.isTerminal ? record.outcome?.rawValue : nil, record.createdAt, record.updatedAt])
                changed.append(SyncKey(.macTask, SyncName.task(record.id)))
            }
            return changed
        }
        if let keys, !keys.isEmpty { await sync.enqueue(keys) }
    }
}
