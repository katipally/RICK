import CloudKit
import Foundation
import GRDB
import RStore
import RSync

private extension CKRecord {
    func str(_ key: String) -> String? { self[key] as? String }
    func num(_ key: String) -> Int? { self[key] as? Int }
    func time(_ key: String) -> Date? { self[key] as? Date }
    func data(_ key: String) -> Data? { self[key] as? Data }
    func put<T: CKRecordValueProtocol>(_ key: String, _ value: T?) { self[key] = value }
    /// Copies the fields `other` actually holds. A field `other` never set is left alone, so a partial record cannot erase the server's.
    func take(_ keys: [String], from other: CKRecord) { for key in keys where other[key] != nil { self[key] = other[key] } }
    func flag(_ key: String) -> Bool { (num(key) ?? 0) != 0 }
}

private func localID(_ key: SyncKey, dropping prefix: String) -> String { String(key.name.dropFirst(prefix.count)) }

private func sent(_ type: SyncType, _ recordName: String, in db: Database) throws -> Bool {
    try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_record WHERE record_type = ? AND record_name = ? AND system_fields IS NOT NULL)", arguments: [type.rawValue, recordName]) ?? false
}

private func reference(_ target: SyncKey) -> CKRecord.Reference { CKRecord.Reference(recordID: target.recordID, action: .deleteSelf) }

/// The codecs of the `rick-work` zone. `settings` is non-nil only on a Mac: it is what tells a Mac's save of a `MacTask` from a phone's, because the two own different fields (D2).
public enum WorkCodecs {
    public static func all(database: RickDatabase, device: String, settings: SettingsApplying?) -> [any RecordCodec] {
        [MacTaskCodec(device: device, isMac: settings != nil), MacStepCodec(), ApprovalPromptCodec(), ApprovalDecisionCodec(device: device),
         PresenceCodec(device: device), MacPreferenceCodec(device: device, settings: settings), LeaseCodec(), NoticeCodec(),
         ConnectionsSnapshotCodec(device: device), ConnectionsRequestCodec(device: device, settings: settings)]
    }
}

/// A notice waiting to be sent. The Mac has no table for it, so the draft lives in `sync_state` until the record is sent.
public struct WorkNotice: Codable, Sendable, Equatable {
    /// `needsYouQuick` and `needsYouSecure` are a request the phone may allow in place, and one that needs the person's face first. `needsYou` is one it may only review.
    /// `reply` is Rick's answer in a conversation: its `taskID` names the conversation, which the alert opens. A reminder's `nudge` carries its agenda id there.
    public enum Kind: String, Codable, Sendable, CaseIterable { case needsYou, needsYouQuick, needsYouSecure, question, finished, failed, nudge, reply }
    public var kind: Kind
    public var title: String
    public var taskID: String?
    /// The pending request a `needsYou` notice is about, so a tap opens that one.
    public var approvalID: String?
    public var createdAt: Date
    /// The answers the task suggested for its question or its end, for the phone's alert and Island to offer.
    public var replies: [String]?

    public init(kind: Kind, title: String, taskID: String? = nil, approvalID: String? = nil, createdAt: Date = .now, replies: [String]? = nil) {
        self.kind = kind; self.title = title; self.taskID = taskID; self.approvalID = approvalID; self.createdAt = createdAt; self.replies = replies
    }

    static func stateKey(_ id: String) -> String { "notice." + id }

    /// Stores the draft and returns the key to enqueue. A notice staged under the same `id` is the same record, so what happens once alerts once.
    public func stage(in db: Database, id: String = UUID().uuidString) throws -> SyncKey {
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [Self.stateKey(id), try JSONEncoder().encode(self)])
        return SyncKey(.notice, SyncName.notice(id))
    }
}

/// What the phone asked of a Mac's power settings, kept in `sync_state` until it is sent. A field left nil is not changed.
struct MacPreferenceDraft: Codable, Sendable {
    var stayReachable: Bool?
    var lidAwake: Bool?
    var awakeUntil: Date?
    var editedAt: Date

    static func stateKey(_ mac: String) -> String { "macpref." + mac }
}

struct MacTaskCodec: RecordCodec {
    static let phoneFields = ["origin", "conversation", "goal", "doneWhen", "title", "cancelRequested", "cancelRequestedAt", "createdAt"]
    static let macFields = ["state", "claimedBy", "claimedAt", "engineTask", "progress", "report", "outcome", "stepCount", "updatedAt"]
    let device: String
    let isMac: Bool
    var type: SyncType { .macTask }

    /// A new record carries every field; after that each side writes only its own, so an edit never sends the other side's stale copy.
    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM mac_task WHERE id = ?", arguments: [localID(key, dropping: "task-")]) else { return .gone }
        let fresh = record.recordChangeTag == nil
        if fresh || !isMac {
            record.put("origin", row["origin"] as String)
            record.put("conversation", row["conversation"] as String?)
            record.put("goal", row["goal"] as String)
            record.put("doneWhen", row["done_when"] as String?)
            record.put("title", row["title"] as String?)
            record.put("createdAt", row["created_at"] as Date)
            let cancel: Bool = row["cancel_requested"]
            record.put("cancelRequested", cancel ? 1 : 0)
            if cancel { record.put("cancelRequestedAt", Date.now) }
        }
        if fresh || isMac {
            record.put("state", row["state"] as String)
            record.put("claimedBy", row["claimed_by"] as String?)
            record.put("engineTask", row["engine_task"] as String?)
            record.put("progress", row["progress"] as String)
            record.put("report", row["report"] as String?)
            record.put("outcome", row["outcome"] as String?)
            record.put("stepCount", row["step_count"] as Int)
            record.put("updatedAt", row["updated_at"] as Date)
        }
        return .send
    }

    /// A Mac keeps the state of a task it holds and takes only the phone's cancel request; everything else is the server copy. `cancel_requested` only moves from 0 to 1.
    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let origin = record.str("origin"), let goal = record.str("goal"), let createdAt = record.time("createdAt") else { return .ignored }
        let id = String(record.recordID.recordName.dropFirst("task-".count))
        let cancel = record.flag("cancelRequested")
        let heldHere = try isMac && Bool.fetchOne(db, sql: "SELECT claimed_by = ? FROM mac_task WHERE id = ?", arguments: [device, id]) == true
        if heldHere {
            if cancel { try db.execute(sql: "UPDATE mac_task SET cancel_requested = 1 WHERE id = ?", arguments: [id]) }
            return .applied(touched: [id])
        }
        try db.execute(sql: """
            INSERT INTO mac_task (id, origin, conversation, goal, done_when, title, state, claimed_by, engine_task, progress, report, outcome, step_count, cancel_requested, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET origin = excluded.origin, conversation = excluded.conversation, goal = excluded.goal, done_when = excluded.done_when, title = excluded.title,
                state = excluded.state, claimed_by = excluded.claimed_by, engine_task = excluded.engine_task, progress = excluded.progress, report = excluded.report, outcome = excluded.outcome,
                step_count = excluded.step_count, cancel_requested = MAX(cancel_requested, excluded.cancel_requested), updated_at = excluded.updated_at
            """, arguments: [id, origin, record.str("conversation"), goal, record.str("doneWhen"), record.str("title"), record.str("state") ?? MacTaskState.requested.rawValue, record.str("claimedBy"),
                             record.str("engineTask"), record.str("progress") ?? "", record.str("report"), record.str("outcome"), record.num("stepCount") ?? 0, cancel,
                             createdAt, record.time("updatedAt") ?? createdAt])
        return .applied(touched: [id])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM mac_task WHERE id = ?", arguments: [localID(key, dropping: "task-")])
    }

    /// The Mac that saved first keeps the claim. A Mac that lost it gets the server copy back untouched, so it re-sends nothing.
    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        if isMac {
            if let holder = server.str("claimedBy"), holder != device { return server }
            server.take(Self.macFields, from: local)
        } else {
            server.take(Self.phoneFields, from: local)
        }
        return server
    }
}

struct MacStepCodec: RecordCodec {
    var type: SyncType { .macStep }

    /// `step-<taskId>-<n>`: a task id holds dashes of its own, so `n` is what follows the last one.
    static func parts(of recordName: String) -> (task: String, n: Int)? {
        let body = recordName.dropFirst("step-".count)
        guard let dash = body.lastIndex(of: "-"), let n = Int(body[body.index(after: dash)...]) else { return nil }
        return (String(body[..<dash]), n)
    }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let (task, n) = Self.parts(of: key.name),
              let row = try Row.fetchOne(db, sql: "SELECT * FROM mac_step WHERE task_id = ? AND n = ?", arguments: [task, n]) else { return .gone }
        let parent = SyncKey(.macTask, SyncName.task(task))
        guard try sent(.macTask, parent.name, in: db) else { return .wait }
        record.put("task", reference(parent))
        record.put("n", n)
        record.put("kind", row["kind"] as String)
        record.put("title", row["title"] as String)
        record.put("detail", row["detail"] as String?)
        record.put("status", row["status"] as String)
        record.put("ms", row["ms"] as Int?)
        record.put("at", row["at"] as Date)
        return .send
    }

    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let (task, n) = Self.parts(of: record.recordID.recordName), let kind = record.str("kind"), let title = record.str("title"), let status = record.str("status"),
              try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM mac_task WHERE id = ?)", arguments: [task]) == true else { return .ignored }
        try db.execute(sql: "INSERT OR REPLACE INTO mac_step (task_id, n, kind, title, detail, status, ms, at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                       arguments: [task, n, kind, title, record.str("detail"), status, record.num("ms"), record.time("at") ?? .now])
        return .applied(touched: [task])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        guard let (task, n) = Self.parts(of: key.name) else { return }
        try db.execute(sql: "DELETE FROM mac_step WHERE task_id = ? AND n = ?", arguments: [task, n])
    }

    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        server.take(["kind", "title", "detail", "status", "ms", "at"], from: local)
        return server
    }
}

/// The Mac writes the prompt; the phone's answer sits in the same row (`decision`, `hold_ms`) and travels as an `ApprovalDecision`.
struct ApprovalPromptCodec: RecordCodec {
    private static let fields = ["taskId", "tool", "action", "summary", "truncated", "risk", "shownRisk", "device", "deviceName", "expiresAt", "createdAt", "state", "decidedBy", "decidedAt", "scopes", "askEveryTime"]
    var type: SyncType { .approvalPrompt }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM approval_prompt WHERE id = ?", arguments: [localID(key, dropping: "appr-")]) else { return .gone }
        if let task: String = row["task_id"] {
            guard try sent(.macTask, SyncName.task(task), in: db) else { return .wait }
            record.put("task", reference(SyncKey(.macTask, SyncName.task(task))))
            record.put("taskId", task)
        }
        record.put("tool", row["tool"] as String)
        record.put("action", row["action"] as String)
        record.put("summary", row["summary"] as String)
        record.put("truncated", (row["truncated"] as Bool) ? 1 : 0)
        record.put("risk", row["risk"] as String)
        record.put("shownRisk", row["shown_risk"] as String?)
        record.put("device", row["device"] as String)
        record.put("deviceName", row["device_name"] as String)
        record.put("expiresAt", row["expires_at"] as Date)
        record.put("createdAt", row["created_at"] as Date)
        record.put("state", row["state"] as String)
        record.put("decidedBy", row["decided_by"] as String?)
        record.put("decidedAt", row["decided_at"] as Date?)
        record.put("scopes", row["scopes"] as String?)
        record.put("askEveryTime", (row["ask_every_time"] as Bool) ? 1 : 0)
        return .send
    }

    /// Keeps the decision the phone wrote locally: the prompt record never carries it.
    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let tool = record.str("tool"), let action = record.str("action"), let summary = record.str("summary"), let risk = record.str("risk"), let device = record.str("device"),
              let deviceName = record.str("deviceName"), let expiresAt = record.time("expiresAt"), let createdAt = record.time("createdAt") else { return .ignored }
        let id = String(record.recordID.recordName.dropFirst("appr-".count))
        try db.execute(sql: """
            INSERT INTO approval_prompt (id, task_id, tool, action, summary, truncated, risk, shown_risk, device, device_name, expires_at, created_at, state, decided_by, decided_at, scopes, ask_every_time)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET task_id = excluded.task_id, tool = excluded.tool, action = excluded.action, summary = excluded.summary, truncated = excluded.truncated,
                risk = excluded.risk, shown_risk = excluded.shown_risk, device = excluded.device, device_name = excluded.device_name, expires_at = excluded.expires_at,
                created_at = excluded.created_at, state = excluded.state, decided_by = excluded.decided_by, decided_at = excluded.decided_at, scopes = excluded.scopes,
                ask_every_time = excluded.ask_every_time
            """, arguments: [id, record.str("taskId"), tool, action, summary, record.flag("truncated"), risk, record.str("shownRisk"), device, deviceName, expiresAt, createdAt,
                             record.str("state") ?? ApprovalState.pending.rawValue, record.str("decidedBy"), record.time("decidedAt"), record.str("scopes"), record.flag("askEveryTime")])
        return .applied(touched: [id])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM approval_prompt WHERE id = ?", arguments: [localID(key, dropping: "appr-")])
    }

    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        server.take(Self.fields, from: local)
        return server
    }
}

/// Append-only: the first decision for a prompt is the only one. The phone encodes it from its prompt row; the Mac stores it there for `PhoneApprovals` to validate.
struct ApprovalDecisionCodec: RecordCodec {
    let device: String
    var type: SyncType { .approvalDecision }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        let id = localID(key, dropping: "decision-")
        guard let row = try Row.fetchOne(db, sql: "SELECT decision, hold_ms, decided_at FROM approval_prompt WHERE id = ? AND decision IS NOT NULL", arguments: [id]) else { return .gone }
        record.put("approvalId", id)
        record.put("decision", row["decision"] as String)
        record.put("decidedAt", row["decided_at"] as Date?)
        record.put("device", device)
        record.put("holdMs", row["hold_ms"] as Int?)
        return .send
    }

    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let id = record.str("approvalId"), let decision = record.str("decision") else { return .ignored }
        try db.execute(sql: "UPDATE approval_prompt SET decision = ?, hold_ms = ?, decided_at = COALESCE(decided_at, ?) WHERE id = ? AND decision IS NULL",
                       arguments: [decision, record.num("holdMs") ?? 0, record.time("decidedAt"), id])
        return db.changesCount > 0 ? .applied(touched: [id]) : .ignored
    }

    func remove(_ key: SyncKey, in db: Database) throws {}

    func merge(local: CKRecord, server: CKRecord) -> CKRecord { server }
}

/// Each device writes only its own presence. A device's own row is never overwritten by a fetched copy.
struct PresenceCodec: RecordCodec {
    let device: String
    var type: SyncType { .presence }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM presence WHERE device = ?", arguments: [localID(key, dropping: "presence-")]) else { return .gone }
        record.put("deviceId", row["device"] as String)
        record.put("name", row["name"] as String)
        record.put("platform", row["platform"] as String)
        record.put("state", row["state"] as String)
        for (field, column) in [("plugged", "plugged"), ("holding", "holding"), ("lowPower", "low_power"), ("lidHelperReady", "lid_helper"), ("stayReachable", "stay_reachable"), ("lidAwake", "lid_awake"), ("lidWanted", "lid_wanted")] {
            record.put(field, (row[column] as Bool?).map { $0 ? 1 : 0 })
        }
        record.put("holdRelease", row["hold_release"] as String?)
        record.put("holdReason", row["hold_reason"] as String?)
        record.put("holdUntil", row["hold_until"] as Date?)
        record.put("learnedThrough", row["learned_through"] as Date?)
        record.put("activeTask", row["active_task"] as String?)
        record.put("heartbeatAt", row["heartbeat_at"] as Date)
        record.put("appVersion", row["app_version"] as String?)
        return .send
    }

    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let id = record.str("deviceId"), id != device, let name = record.str("name"), let platform = record.str("platform"), let state = record.str("state"), let beat = record.time("heartbeatAt") else { return .ignored }
        var values: [(any DatabaseValueConvertible)?] = [id, name, platform, state]
        values += ["plugged", "holding", "lowPower", "lidHelperReady", "stayReachable", "lidAwake", "lidWanted"].map { record.num($0).map { $0 != 0 } }
        values += [record.str("holdRelease"), record.str("activeTask"), beat, record.str("appVersion"), record.str("holdReason"), record.time("holdUntil"), record.time("learnedThrough")]
        try db.execute(sql: "INSERT OR REPLACE INTO presence (device, name, platform, state, plugged, holding, low_power, lid_helper, stay_reachable, lid_awake, lid_wanted, hold_release, active_task, heartbeat_at, app_version, hold_reason, hold_until, learned_through) VALUES (\(databaseQuestionMarks(count: values.count)))",
                       arguments: StatementArguments(values))
        return .applied(touched: [id])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM presence WHERE device = ?", arguments: [localID(key, dropping: "presence-")])
    }

    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        server.take(["deviceId", "name", "platform", "state", "plugged", "holding", "lowPower", "lidHelperReady", "stayReachable", "lidAwake", "lidWanted", "holdRelease", "holdReason", "holdUntil", "learnedThrough",
                     "activeTask", "heartbeatAt", "appVersion"], from: local)
        return server
    }
}

/// The phone writes the wish; the Mac applies it to its own settings and mirrors the result into its presence.
struct MacPreferenceCodec: RecordCodec {
    let device: String
    let settings: SettingsApplying?
    var type: SyncType { .macPreference }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let data = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [MacPreferenceDraft.stateKey(localID(key, dropping: "macpref-"))]),
              let draft = try? JSONDecoder().decode(MacPreferenceDraft.self, from: data) else { return .gone }
        record.put("stayReachable", draft.stayReachable.map { $0 ? 1 : 0 })
        record.put("lidAwake", draft.lidAwake.map { $0 ? 1 : 0 })
        record.put("awakeUntil", draft.awakeUntil)
        record.put("editedAt", draft.editedAt)
        return .send
    }

    /// Applies only the record addressed to this Mac, and only when it is newer than the one applied last.
    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let settings, record.recordID.recordName == SyncName.macPreference(device: device), let edited = record.time("editedAt") else { return .ignored }
        let stateKey = MacPreferenceDraft.stateKey(device)
        if let data = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [stateKey]),
           let last = try? JSONDecoder().decode(MacPreferenceDraft.self, from: data), last.editedAt >= edited { return .ignored }
        let draft = MacPreferenceDraft(stayReachable: record.num("stayReachable").map { $0 != 0 }, lidAwake: record.num("lidAwake").map { $0 != 0 }, awakeUntil: record.time("awakeUntil"), editedAt: edited)
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [stateKey, try JSONEncoder().encode(draft)])
        Task { await settings.applyMacPreference(stayReachable: draft.stayReachable, lidAwake: draft.lidAwake, awakeUntil: draft.awakeUntil) }
        return .applied(touched: [device])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM sync_state WHERE key = ?", arguments: [MacPreferenceDraft.stateKey(localID(key, dropping: "macpref-"))])
    }

    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        guard let mine = local.time("editedAt"), mine > (server.time("editedAt") ?? .distantPast) else { return server }
        server.take(["stayReachable", "lidAwake", "awakeUntil", "editedAt"], from: local)
        return server
    }
}

/// The Mac writes its whole snapshot from its `mac_connections` row; a phone stores what it fetched there and never writes one.
struct ConnectionsSnapshotCodec: RecordCodec {
    let device: String
    var type: SyncType { .connectionsSnapshot }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let payload = try Data.fetchOne(db, sql: "SELECT payload FROM mac_connections WHERE device = ?", arguments: [localID(key, dropping: "connsnap-")]) else { return .gone }
        record.put("payload", payload)
        return .send
    }

    /// A payload this build cannot read leaves the stored one alone.
    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        let id = String(record.recordID.recordName.dropFirst("connsnap-".count))
        guard id != device, let payload = record.data("payload"), (try? JSONDecoder().decode(ConnectionsSnapshot.self, from: payload)) != nil else { return .ignored }
        try db.execute(sql: "INSERT OR REPLACE INTO mac_connections (device, payload) VALUES (?, ?)", arguments: [id, payload])
        return .applied(touched: [id])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM mac_connections WHERE device = ?", arguments: [localID(key, dropping: "connsnap-")])
    }

    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        server.take(["payload"], from: local)
        return server
    }
}

/// The phone writes the toggles it wants; the Mac applies each one that is newer than the last it applied and still inside `WorkLimits.connectionRequestWindow`, then keeps the draft as its watermark.
struct ConnectionsRequestCodec: RecordCodec {
    let device: String
    let settings: SettingsApplying?
    var type: SyncType { .connectionsRequest }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let draft = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [ConnectionsRequestDraft.stateKey(localID(key, dropping: "connreq-"))]) else { return .gone }
        record.put("payload", draft)
        return .send
    }

    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let settings, record.recordID.recordName == SyncName.connectionsRequest(device: device), let sent = Self.draft(record) else { return .ignored }
        let stateKey = ConnectionsRequestDraft.stateKey(device)
        let last = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [stateKey]).flatMap { try? JSONDecoder().decode(ConnectionsRequestDraft.self, from: $0) } ?? ConnectionsRequestDraft()
        let changes = sent.changes(since: last, now: .now)
        try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [stateKey, try JSONEncoder().encode(last.merged(with: sent).fresh(at: .now))])
        guard !changes.isEmpty else { return .ignored }
        Task { await settings.applyConnections(changes) }
        return .applied(touched: [device])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM sync_state WHERE key = ?", arguments: [ConnectionsRequestDraft.stateKey(localID(key, dropping: "connreq-"))])
    }

    /// Both sides' choices survive, the later one per item winning.
    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        guard let mine = Self.draft(local), let combined = try? JSONEncoder().encode((Self.draft(server) ?? ConnectionsRequestDraft()).merged(with: mine)) else { return server }
        server.put("payload", combined)
        return server
    }

    private static func draft(_ record: CKRecord) -> ConnectionsRequestDraft? {
        record.data("payload").flatMap { try? JSONDecoder().decode(ConnectionsRequestDraft.self, from: $0) }
    }
}

/// A compare-and-swap record: the save that reaches the server first holds the lease unless the one there has expired.
struct LeaseCodec: RecordCodec {
    var type: SyncType { .lease }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM lease WHERE segment = ?", arguments: [localID(key, dropping: "lease-")]) else { return .gone }
        let expires: Date = row["expires_at"]
        record.put("segment", row["segment"] as String)
        record.put("holder", row["holder"] as String)
        record.put("token", row["token"] as String)
        record.put("acquiredAt", expires.addingTimeInterval(-WorkLimits.leaseTTL))
        record.put("expiresAt", expires)
        return .send
    }

    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let segment = record.str("segment"), let holder = record.str("holder"), let token = record.str("token"), let expires = record.time("expiresAt") else { return .ignored }
        try db.execute(sql: "INSERT OR REPLACE INTO lease (segment, holder, token, expires_at) VALUES (?, ?, ?, ?)", arguments: [segment, holder, token, expires])
        return .applied(touched: [segment])
    }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM lease WHERE segment = ?", arguments: [localID(key, dropping: "lease-")])
    }

    /// The server's lease stands while it is unexpired and held by someone else; the caller sees `conflict` and reads the holder from the row the fetch brings.
    func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let foreign = server.str("holder") != local.str("holder") && (server.time("expiresAt") ?? .distantPast) > .now
        if !foreign { server.take(["segment", "holder", "token", "acquiredAt", "expiresAt"], from: local) }
        return server
    }
}

/// Append-only, written by the Mac from a draft in `sync_state` (`WorkNotice.stage`). The phone never encodes one.
struct NoticeCodec: RecordCodec {
    var type: SyncType { .notice }

    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let data = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [WorkNotice.stateKey(localID(key, dropping: "notice-"))]),
              let notice = try? JSONDecoder().decode(WorkNotice.self, from: data) else { return .gone }
        record.put("kind", notice.kind.rawValue)
        record.put("title", notice.title)
        record.put("taskId", notice.taskID)
        record.put("approvalId", notice.approvalID)
        record.put("replies", notice.replies.flatMap { $0.isEmpty ? nil : String(decoding: (try? JSONEncoder().encode($0)) ?? Data(), as: UTF8.self) })
        record.put("createdAt", notice.createdAt)
        return .send
    }

    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome { .ignored }

    func remove(_ key: SyncKey, in db: Database) throws {
        try db.execute(sql: "DELETE FROM sync_state WHERE key = ?", arguments: [WorkNotice.stateKey(localID(key, dropping: "notice-"))])
    }

    func merge(local: CKRecord, server: CKRecord) -> CKRecord { server }
}
