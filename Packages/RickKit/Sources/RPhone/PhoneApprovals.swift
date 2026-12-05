import Foundation
import GRDB
import RChat
import RCore
import RHome
import RStore
import RSync

/// Puts the Mac's pending approvals on the phone and answers the Mac's approver from the phone's decision (D5). The Mac stays the authority: the decision is checked against the approval
/// the approver still holds, never against what the synced record says. The phone may answer with any scope the request offers; an answer broader than once needs the same hold a high risk one does.
@MainActor
public final class PhoneApprovals {
    /// What this Mac wrote for one prompt. A decision is honored only for content that still matches it.
    private struct Published {
        let tool: String, action: String, summary: String, risk: String, shownRisk: String?
        let truncated: Bool
        let scopes: [ApprovalDecision]
        let askEveryTime: Bool
        let createdAt: Date, expiresAt: Date
    }

    private struct Decided: Sendable {
        var decision: String, holdMs: Int, state: String
        var tool: String, action: String, summary: String, risk: String, shownRisk: String?
        var truncated: Bool
    }

    private struct DecisionSink: SyncChangeSink {
        let handle: @Sendable (Set<String>) async -> Void
        func synced(_ keys: Set<SyncKey>) async {
            let ids = Set(keys.filter { $0.type == .approvalDecision }.map { String($0.name.dropFirst("decision-".count)) })
            if !ids.isEmpty { await handle(ids) }
        }
    }

    private static let arming = Double(Risk.armingDelay.components.seconds) + Double(Risk.armingDelay.components.attoseconds) / 1e18

    private let approver: Approver
    private let sync: any Syncing
    private let database: RickDatabase
    private let relay: MacWorkRelay
    private let away: @MainActor () -> Bool
    private let rules: @MainActor () -> PhoneSettings
    private let device: MacDeviceInfo
    private let notices: NoticeWriter
    private var published: [String: Published] = [:]
    private var answering: Set<String> = []
    private var chain: Task<Void, Never>?
    private var running = false

    /// `notify` says whether the person wants task updates (`notifyTaskUpdates`); the approval itself is published either way, unless `rules` says the iPhone may not approve.
    public init(approver: Approver, sync: any Syncing, database: RickDatabase, relay: MacWorkRelay, away: @escaping @MainActor () -> Bool, device: MacDeviceInfo, notify: @escaping @MainActor () -> Bool = { true },
                rules: @escaping @MainActor () -> PhoneSettings = { PhoneSettings() }) {
        self.approver = approver; self.sync = sync; self.database = database; self.relay = relay; self.away = away; self.rules = rules; self.device = device
        notices = NoticeWriter(sync: sync, database: database, enabled: notify, away: away, rules: rules)
    }

    public func start() {
        guard !running else { return }
        running = true
        approver.observe { [weak self] in self?.changed($0) }
        let sink = DecisionSink { [weak self] ids in await self?.decided(ids) }
        let sync = sync
        Task { await sync.addSink(sink) }
        later { await self.expireLeftovers() }
    }

    /// Nothing more is published or answered. The approver and the sync coordinator have no way to unregister, so their callbacks end here.
    public func stop() { running = false }

    // MARK: publishing

    private func changed(_ change: Approver.Change) {
        guard running else { return }
        switch change {
        case .requested(let pending):
            Task { await publish(pending) }
        case .resolved(let id):
            guard let shown = published.removeValue(forKey: id), !answering.contains(id) else { return }
            let state: ApprovalState = Date.now >= shown.expiresAt.addingTimeInterval(-1) ? .expired : .answeredOnMac
            later { await self.finish(id, state, by: nil) }
        }
    }

    private func publish(_ pending: PendingApproval) async {
        let request = pending.request
        guard await eligible(request), running, approver.pending.contains(where: { $0.id == pending.id }) else { return }
        let head = String(request.summary.prefix(WorkLimits.summaryMax * 2))
        let shown = Published(tool: request.tool, action: request.action, summary: MacStepMapper.clip(Redaction.redact(head), WorkLimits.summaryMax), risk: request.risk.rawValue,
                              shownRisk: request.shownRisk?.rawValue, truncated: request.summary.count > WorkLimits.summaryMax, scopes: request.scopes, askEveryTime: request.askEveryTime, createdAt: .now, expiresAt: pending.expiresAt)
        published[pending.id] = shown
        let tasks = [request.taskID, request.parentTaskID].compactMap { $0 }
        let id = pending.id, me = device
        later {
            let key = try? await self.database.writer.mappedWrite { db -> SyncKey in
                let task = try String.fetchOne(db, sql: "SELECT id FROM mac_task WHERE id IN (?, ?) OR engine_task IN (?, ?) LIMIT 1", arguments: [tasks.first, tasks.last, tasks.first, tasks.last])
                try db.execute(sql: """
                    INSERT OR REPLACE INTO approval_prompt (id, task_id, tool, action, summary, truncated, risk, shown_risk, device, device_name, expires_at, created_at, state, scopes, ask_every_time)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, task, shown.tool, shown.action, shown.summary, shown.truncated, shown.risk, shown.shownRisk, me.id, me.name, shown.expiresAt, shown.createdAt, ApprovalState.pending.rawValue, ApprovalScopes.encode(shown.scopes), shown.askEveryTime])
                return SyncKey(.approvalPrompt, SyncName.approval(id))
            }
            guard let key else { return }
            await self.send(key)
        }
        let way = RemoteApprovalPolicy.way(tool: request.tool, summary: request.summary, truncated: shown.truncated, risk: request.badge, askEveryTime: request.askEveryTime)
        await notices.needsYou(title: request.taskLabel ?? request.tool, task: request.parentTaskID ?? request.taskID, approval: id, way: way)
    }

    /// The iPhone may approve, and the task is one a phone started or the person is away from the Mac and an iPhone has been seen lately.
    private func eligible(_ request: ApprovalRequest) async -> Bool {
        guard rules().canApprove else { return false }
        for task in [request.taskID, request.parentTaskID].compactMap({ $0 }) {
            if await relay.owns(task) { return true }
        }
        guard request.caller == "task", away() else { return false }
        let cutoff = Date.now.addingTimeInterval(-WorkLimits.projectionPresenceWindow)
        return (try? await database.reader.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM presence WHERE platform = 'ios' AND heartbeat_at > ?)", arguments: [cutoff])
        }) ?? false
    }

    // MARK: deciding

    private func decided(_ ids: Set<String>) async {
        guard running else { return }
        for id in ids where published[id] != nil { await settle(id) }
    }

    private func settle(_ id: String) async {
        let me = device.id
        let found = try? await database.reader.read { db in
            try Row.fetchOne(db, sql: """
                SELECT decision, hold_ms, state, tool, action, summary, risk, shown_risk, truncated FROM approval_prompt WHERE id = ? AND device = ? AND decision IS NOT NULL
                """, arguments: [id, me]).map {
                Decided(decision: $0["decision"], holdMs: $0["hold_ms"] ?? 0, state: $0["state"], tool: $0["tool"], action: $0["action"], summary: $0["summary"], risk: $0["risk"], shownRisk: $0["shown_risk"], truncated: $0["truncated"])
            }
        }
        // Everything below runs without a suspension, so a second pass for the same prompt finds it already taken out of `published`.
        guard let answer = found, answer.state == ApprovalState.pending.rawValue, let shown = published[id], let live = approver.pending.first(where: { $0.id == id }) else { return }
        let now = Date.now
        guard let decision = ApprovalDecision(rawValue: answer.decision) else {
            RickLog.error("Ignored a phone approval with a decision this Mac does not know")
            return
        }
        if decision != .deny {
            guard rules().canApprove else {
                RickLog.error("Ignored a phone approval: approving from the iPhone is turned off")
                return
            }
            // The decision record does not say whether it came from the card or a banner button, so an askEveryTime request is kept out of banners and the Island on the phone (`RemoteApprovalPolicy`), not refused here.
            let same = answer.tool == shown.tool && answer.action == shown.action && answer.summary == shown.summary && answer.risk == shown.risk && answer.shownRisk == shown.shownRisk && answer.truncated == shown.truncated
            guard same, !shown.truncated, now < shown.expiresAt else {
                RickLog.error("Ignored a phone approval that did not match the prompt the Mac showed")
                return
            }
            guard !(live.request.badge.isHighStakes || decision != .allowOnce) || (answer.holdMs >= WorkLimits.holdToAllowMs && now.timeIntervalSince(shown.createdAt) >= Self.arming) else {
                RickLog.error("Ignored a phone approval that was not held long enough")
                return
            }
        }
        answering.insert(id)
        let result = approver.answer(id, decision, by: .phone)
        let state: ApprovalState = result == .accepted ? (decision == .deny ? .denied : .allowed) : .answeredOnMac
        later {
            var name: String?
            if result == .accepted { name = await self.phoneName() }
            await self.finish(id, state, by: name)
            self.answering.remove(id)
        }
    }

    // MARK: writing

    /// Writes run one after another, so a prompt's resolution never lands before its own insert.
    private func later(_ work: @escaping @MainActor () async -> Void) {
        let previous = chain
        chain = Task {
            await previous?.value
            await work()
        }
    }

    private func finish(_ id: String, _ state: ApprovalState, by name: String?) async {
        let stamp = Date.now
        let key = try? await database.writer.mappedWrite { db -> SyncKey? in
            try db.execute(sql: "UPDATE approval_prompt SET state = ?, decided_by = ?, decided_at = ? WHERE id = ? AND state = 'pending'", arguments: [state.rawValue, name.map { "phone:" + $0 }, stamp, id])
            return db.changesCount == 1 ? SyncKey(.approvalPrompt, SyncName.approval(id)) : nil
        }
        if let key { await send(key) }
    }

    /// The prompt records are not priority records, so they go out now: a card that lags behind the Mac is a card nobody can answer.
    private func send(_ key: SyncKey) async {
        let sync = sync
        Task { _ = await sync.flush([key]) }
    }

    private func phoneName() async -> String? {
        try? await database.reader.read { db in try String.fetchOne(db, sql: "SELECT name FROM presence WHERE platform = 'ios' ORDER BY heartbeat_at DESC LIMIT 1") }
    }

    /// Prompts a previous run left pending can never be answered: the approver that held them is gone.
    private func expireLeftovers() async {
        let me = device.id
        let keys = (try? await database.writer.mappedWrite { db -> [SyncKey] in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM approval_prompt WHERE state = 'pending' AND device = ?", arguments: [me])
            for id in ids { try db.execute(sql: "UPDATE approval_prompt SET state = 'expired' WHERE id = ?", arguments: [id]) }
            return ids.map { SyncKey(.approvalPrompt, SyncName.approval($0)) }
        }) ?? []
        if !keys.isEmpty { await sync.enqueue(keys) }
    }
}
