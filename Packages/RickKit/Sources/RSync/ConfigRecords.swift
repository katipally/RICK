import CloudKit
import Foundation
import GRDB
import RHome
import RStore

enum FieldClocks {
    static func encode(_ clocks: [String: Int]) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(clocks)
    }

    static func decode(_ record: CKRecord) -> [String: Int] {
        record.data("clocks").flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    /// True when `field` on side `a` beats side `b`: the larger clock, and on a tie the larger device id, so both devices decide alike.
    static func wins(_ field: String, _ a: [String: Int], over b: [String: Int], from aDevice: String?, against bDevice: String?) -> Bool {
        let (mine, theirs) = (a[field] ?? 0, b[field] ?? 0)
        return mine > theirs || (mine == theirs && (aDevice ?? "") > (bDevice ?? ""))
    }
}

extension RickSettings {
    /// The settings that follow the person to every device, spelled as in `settings.json`. Everything else is this device's: approvals (`always_allow`,
    /// `approval_mode`, `sentinel_*`), voice, notch, browser and shortcut keys, sources and meetings, `phone_enabled`, and the Mac hardware
    /// keys `stay_reachable` and `lid_awake` (those travel as a `MacPreference`). A key added later syncs nothing until it is listed here.
    static let syncedKeys = [
        "model", "cloud_consent", "cloud_base_urls", "reasoning_effort", "image_output", "image_output_models", "custom_instructions", "memory_suggestions",
        "learn_automatically", "turn_usage_limit", "daily_usage_limit", "unattended_usage_limit", "notify_task_updates", "proactive",
    ]

    /// What a fresh install holds, so a first sync sees only what the person changed.
    static let syncedDefaults = (try? RickSettings().syncedValues()) ?? [:]

    /// Each synced key's value as a JSON fragment, `null` when the key is unset. Fragments compare as text.
    func syncedValues() throws -> [String: String] {
        let object = try JSONSerialization.jsonObject(with: encoded()) as? [String: Any] ?? [:]
        return try Dictionary(uniqueKeysWithValues: Self.syncedKeys.map { key in
            (key, String(decoding: try JSONSerialization.data(withJSONObject: object[key] ?? NSNull(), options: [.fragmentsAllowed, .sortedKeys]), as: UTF8.self))
        })
    }

    /// These settings with `values` laid over them, through the same tolerant decode as the file, so a value this version cannot read keeps the default.
    func applying(_ values: [String: String]) throws -> RickSettings {
        var object = try JSONSerialization.jsonObject(with: encoded()) as? [String: Any] ?? [:]
        for (key, fragment) in values where Self.syncedKeys.contains(key) {
            let value = try JSONSerialization.jsonObject(with: Data(fragment.utf8), options: .fragmentsAllowed)
            if value is NSNull { object[key] = nil } else { object[key] = value }
        }
        return try RickSettings.decode(JSONSerialization.data(withJSONObject: object))
    }
}

/// Moves the synced settings between `settings.json` and the sync tables. `settings_values` holds what this device last had or received for each synced key, so an edit is
/// a difference from it; `settings_pending` holds remote values committed by an apply and not yet written to the file (the write goes through the main-actor `ConfigFile`,
/// which an apply transaction cannot reach). A pending key is never read as a local edit, so a crash between the two cannot send an old value back out.
struct SettingsSync: Sendable {
    private static let valuesKey = "settings_values"
    private static let pendingKey = "settings_pending"
    let database: RickDatabase
    let settings: ConfigFile<RickSettings>

    static func load(_ key: String, in db: Database) throws -> [String: String]? {
        try SyncStore.value(key, in: db).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
    }

    private static func save(_ values: [String: String], as key: String, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try SyncStore.set(key, try encoder.encode(values), in: db)
    }

    static func current(in db: Database) throws -> [String: String] { try load(valuesKey, in: db) ?? RickSettings.syncedDefaults }

    /// What this device now holds for each key an apply let the remote win, with its clocks, committed in the apply's transaction.
    static func stage(_ winners: [String: String], clocks: [String: Int], key: SyncKey, in db: Database) throws {
        guard !winners.isEmpty else { return }
        try save(try current(in: db).merging(winners) { $1 }, as: valuesKey, in: db)
        try save((try load(pendingKey, in: db) ?? [:]).merging(winners) { $1 }, as: pendingKey, in: db)
        try SyncStore.setClocks(clocks, of: key, in: db)
    }

    /// Queues `settings` when a synced key differs from what was last held, with a new clock for exactly those keys. O(synced keys).
    func captureEdits() async {
        let local = await MainActor.run { settings.value }
        do {
            let values = try local.syncedValues()
            try await database.writer.write { db in
                let held = try Self.current(in: db), pending = try Self.load(Self.pendingKey, in: db) ?? [:]
                let changed = values.filter { held[$0.key] != $0.value && pending[$0.key] == nil }
                guard !changed.isEmpty else { return }
                let key = SyncKey(.settings, SyncName.settings), stamped = Int(Date.now.timeIntervalSince1970 * 1000)
                var clocks = try SyncStore.clocks(of: key, in: db)
                for name in changed.keys { clocks[name] = stamped }
                try Self.save(held.merging(changed) { $1 }, as: Self.valuesKey, in: db)
                try SyncStore.setClocks(clocks, of: key, in: db)
                try SyncOutbox.enqueue([key], in: db)
            }
        } catch {
            RickLog.error("Could not read the settings that sync: \(RickLog.kind(error), privacy: .public)")
        }
    }

    /// Writes staged remote values to the file through `ConfigFile.update`, then records what the file now holds so the write is not an edit. A file that does not parse keeps
    /// them staged for the next call.
    func drainPending() async {
        do {
            guard let staged = try await database.reader.read({ try SyncStore.value(Self.pendingKey, in: $0) }),
                  let pending = try? JSONDecoder().decode([String: String].self, from: staged), !pending.isEmpty else { return }
            try await MainActor.run { try settings.update { if let next = try? $0.applying(pending) { $0 = next } } }
            let written = await MainActor.run { settings.value }
            let held = try written.syncedValues()
            try await database.writer.write { db in
                try Self.save(try Self.current(in: db).merging(pending.keys.map { ($0, held[$0] ?? "null") }) { $1 }, as: Self.valuesKey, in: db)
                try db.execute(sql: "DELETE FROM sync_state WHERE key = ? AND value = ?", arguments: [Self.pendingKey, staged])
            }
        } catch {
            RickLog.error("Could not apply settings from iCloud: \(RickLog.kind(error), privacy: .public)")
        }
    }
}

/// `settings.json` as one `Settings` record. `values` holds the synced keys (`RickSettings.syncedKeys`) as JSON and `clocks` one millisecond clock per key, so two devices that
/// edit different keys both win and the same key goes to the later edit (a tie to the larger device id). Nothing outside the list is read, sent or written.
public struct SettingsCodec: RecordCodec {
    /// `custom_instructions` is the one free-text value; past this many bytes it is left out so the record stays under CloudKit's 1 MB.
    private static let limit = 700_000
    let sync: SettingsSync

    public init(database: RickDatabase, settings: ConfigFile<RickSettings>) { sync = SettingsSync(database: database, settings: settings) }

    public var type: SyncType { .settings }

    private static func wire(_ values: [String: String]) throws -> Data {
        var object: [String: Any] = [:]
        for (key, fragment) in values where RickSettings.syncedKeys.contains(key) { object[key] = try JSONSerialization.jsonObject(with: Data(fragment.utf8), options: .fragmentsAllowed) }
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    private static func values(of data: Data?) -> [String: String] {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object.reduce(into: [:]) { found, entry in
            guard RickSettings.syncedKeys.contains(entry.key), let fragment = try? JSONSerialization.data(withJSONObject: entry.value, options: [.fragmentsAllowed, .sortedKeys]) else { return }
            found[entry.key] = String(decoding: fragment, as: UTF8.self)
        }
    }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        var values = try SettingsSync.current(in: db)
        var data = try Self.wire(values)
        if data.count > Self.limit {
            values["custom_instructions"] = "null"
            data = try Self.wire(values)
        }
        record.set("values", data)
        record.set("clocks", FieldClocks.encode(try SyncStore.clocks(of: key, in: db)))
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    /// Per key, the remote value wins when its clock is larger. Winners are committed here with their clocks and staged for the file (`SettingsSync.drainPending`, run by `synced`).
    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let data = record.data("values") else { return .ignored }
        let key = SyncKey(.settings, SyncName.settings), remote = Self.values(of: data), theirs = FieldClocks.decode(record)
        let mine = try SyncStore.clocks(of: key, in: db), device = try SyncStore.deviceID(in: db), held = try SettingsSync.current(in: db)
        var clocks = mine, winners: [String: String] = [:]
        for name in RickSettings.syncedKeys {
            guard let value = remote[name], (theirs[name] ?? 0) > 0, FieldClocks.wins(name, theirs, over: mine, from: record.string("originDevice"), against: device) else { continue }
            clocks[name] = theirs[name]
            if value != held[name] { winners[name] = value }
        }
        try SettingsSync.stage(winners, clocks: clocks, key: key, in: db)
        if winners.isEmpty, clocks != mine { try SyncStore.setClocks(clocks, of: key, in: db) }
        return .applied(touched: Set(winners.keys))
    }

    public func remove(_ key: SyncKey, in db: Database) throws {}

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let mine = FieldClocks.decode(local), theirs = FieldClocks.decode(server)
        let ours = Self.values(of: local.data("values")), served = Self.values(of: server.data("values"))
        var values = served, clocks = theirs, won = false
        for name in RickSettings.syncedKeys {
            guard let value = ours[name], value != served[name], FieldClocks.wins(name, mine, over: theirs, from: local.string("originDevice"), against: server.string("originDevice")) else { continue }
            values[name] = value
            clocks[name] = mine[name] ?? 0
            won = true
        }
        if won, let data = try? Self.wire(values) {
            server.set("values", data)
            server.set("clocks", FieldClocks.encode(clocks))
            server.set("originDevice", local.string("originDevice"))
        }
        return server
    }
}

extension SettingsCodec: SyncChangeSink {
    public func synced(_ keys: Set<SyncKey>) async {
        guard keys.contains(where: { $0.type == .settings }) else { return }
        await sync.drainPending()
    }
}

/// `routines` rows as `Routine` records. The definition (`name` to `taskId` below) merges as one group on its own `definition` clock, which only an edit to the definition moves (`sync_routine_definition`),
/// the larger clock winning and a tie going to the larger device id. `updatedAt` is kept for display: the Mac also moves it for its own bookkeeping.
/// `optionsJson` (where it runs, budget, model, notify, retry) is part of the definition. The Mac owns what it computes and does with a routine (`computedZone`, `checkState`, `nextAt`, `runHandledAt`, `status`, `notifiedAt`, `completedAt`, `retryNext`, `retryAttempt`): the Mac never takes them
/// from iCloud once the routine exists, and the phone always does. The phone owns `runRequestedAt` (Run now); both sides keep the later one. `held_offline` and `meeting_id` stay local.
/// A routine defined by a file on the Mac (`filePath`, `fileHash`, `fileText`, `fileSummary`) takes its whole definition from the Mac, whatever the clocks say: the Mac never lets a record change it, and the phone always takes it.
/// Only the switch (`enabled`) is merged by clock. The Mac also owns `proposedHandledAt` and `proposalError`; the phone owns a proposed change to the file (`proposedText`, `proposedBase`, `proposedAt`), and both sides keep the later `proposedAt`.
public struct RoutineCodec: RecordCodec {
    private static let prefix = "rt-"
    private static let definitionKeys = ["name", "prompt", "scheduleJson", "zone", "missed", "checkJson", "enabled", "grantsJson", "action", "timer", "chatId", "taskId", "optionsJson", "updatedAt", "clocks"]
    private static let macKeys = ["computedZone", "checkState", "nextAt", "runHandledAt", "status", "notifiedAt", "completedAt", "retryNext", "retryAttempt",
                                  "filePath", "fileHash", "fileText", "fileSummary", "proposedHandledAt", "proposalError"]
    /// What stays user state on a routine defined by a file, as record fields and as columns.
    private static let switchKeys: Set = ["enabled", "updatedAt", "clocks"]
    private static let switchColumns: Set = ["enabled", "updated_at"]
    private let database: RickDatabase
    private let onScheduleChanged: @Sendable () async -> Void
    private let onRunRequested: @Sendable (String) async -> Void
    private let onProposal: @Sendable (String) async -> Void

    /// The Mac passes closures that post `announceScheduleChange`, start a run and write a file the phone proposed; the phone passes closures that do nothing.
    public init(database: RickDatabase, onScheduleChanged: @escaping @Sendable () async -> Void, onRunRequested: @escaping @Sendable (String) async -> Void,
                onProposal: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.database = database
        self.onScheduleChanged = onScheduleChanged
        self.onRunRequested = onRunRequested
        self.onProposal = onProposal
    }

    public var type: SyncType { .routine }

    private static func text(_ data: Data?) -> String? { data.flatMap { String(validating: $0, as: UTF8.self) } }

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM routines WHERE id = ?", arguments: [String(key.name.dropFirst(Self.prefix.count))]) else { return .gone }
        record.set("name", row["name"] as String)
        record.set("prompt", row["prompt"] as String)
        record.set("scheduleJson", Data((row["schedule_json"] as String).utf8))
        record.set("zone", row["zone"] as String?)
        record.set("missed", row["missed"] as String)
        record.set("checkJson", (row["check_json"] as String?).map { Data($0.utf8) })
        record.set("enabled", (row["enabled"] as Bool) ? 1 : 0)
        record.set("grantsJson", Data((row["grants_json"] as String).utf8))
        record.set("action", row["action"] as String)
        record.set("timer", (row["timer"] as Bool) ? 1 : 0)
        record.set("chatId", row["chat_id"] as String?)
        record.set("taskId", row["task_id"] as String?)
        record.set("optionsJson", Data((row["options_json"] as String).utf8))
        record.set("retryNext", row["retry_next"] as Date?)
        record.set("retryAttempt", row["retry_attempt"] as Int)
        record.set("computedZone", row["computed_zone"] as String?)
        record.set("checkState", (row["check_state"] as String?).map { Data($0.utf8) })
        record.set("nextAt", row["next_at"] as Date?)
        record.set("runHandledAt", row["run_handled_at"] as Date?)
        record.set("status", row["status"] as String)
        record.set("notifiedAt", row["notified_at"] as Date?)
        record.set("completedAt", row["completed_at"] as Date?)
        record.set("createdAt", row["created_at"] as Date)
        record.set("updatedAt", row["updated_at"] as Date)
        record.set("runRequestedAt", row["run_requested_at"] as Date?)
        record.set("filePath", row["file_path"] as String?)
        record.set("fileHash", row["file_hash"] as String?)
        record.set("fileText", (row["file_text"] as String?).map { Data($0.utf8) })
        record.set("fileSummary", (row["file_summary"] as String?).map { Data($0.utf8) })
        record.set("proposedText", (row["proposed_text"] as String?).map { Data($0.utf8) })
        record.set("proposedBase", row["proposed_base"] as String?)
        record.set("proposedAt", row["proposed_at"] as Date?)
        record.set("proposedHandledAt", row["proposed_handled_at"] as Date?)
        record.set("proposalError", row["proposal_error"] as String?)
        record.set("clocks", FieldClocks.encode(try SyncStore.clocks(of: key, in: db)))
        record.set("originDevice", try SyncStore.deviceID(in: db))
        if record.recordChangeTag == nil { record.set("schemaVersion", 1) }
        return .send
    }

    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let name = record.string("name"), let prompt = record.string("prompt"), let schedule = Self.text(record.data("scheduleJson")),
              let created = record.date("createdAt"), let updated = record.date("updatedAt") else { return .ignored }
        let id = record.localID(prefix: Self.prefix)
        let enabled = (record.int("enabled") ?? 1) != 0, requested = record.date("runRequestedAt")
        let definition: [(String, (any DatabaseValueConvertible)?)] = [
            ("name", name), ("prompt", prompt), ("schedule_json", schedule), ("zone", record.string("zone")), ("missed", record.string("missed") ?? "run"),
            ("check_json", Self.text(record.data("checkJson"))), ("enabled", enabled), ("grants_json", Self.text(record.data("grantsJson")) ?? "[]"),
            ("action", record.string("action") ?? "prompt"), ("timer", (record.int("timer") ?? 0) != 0), ("chat_id", record.string("chatId")), ("task_id", record.string("taskId")),
            ("options_json", Self.text(record.data("optionsJson")) ?? "{}"), ("grants_hash", PromptHash.of(prompt)),
        ]
        let owned: [(String, (any DatabaseValueConvertible)?)] = [
            ("computed_zone", record.string("computedZone")), ("check_state", Self.text(record.data("checkState"))), ("next_at", record.date("nextAt")),
            ("run_handled_at", record.date("runHandledAt")), ("status", record.string("status") ?? "open"), ("notified_at", record.date("notifiedAt")), ("completed_at", record.date("completedAt")),
            ("retry_next", record.date("retryNext")), ("retry_attempt", record.int("retryAttempt") ?? 0),
        ]
        let file: [(String, (any DatabaseValueConvertible)?)] = [
            ("file_path", record.string("filePath")), ("file_hash", record.string("fileHash")), ("file_text", Self.text(record.data("fileText"))), ("file_summary", Self.text(record.data("fileSummary"))),
            ("proposed_handled_at", record.date("proposedHandledAt")), ("proposal_error", record.string("proposalError")),
        ]
        let proposal: [(String, (any DatabaseValueConvertible)?)] = [("proposed_text", Self.text(record.data("proposedText"))), ("proposed_base", record.string("proposedBase")), ("proposed_at", record.date("proposedAt"))]
        let key = SyncKey(.routine, record.recordID.recordName), theirs = FieldClocks.decode(record), mine = try SyncStore.clocks(of: key, in: db)
        guard let held = try Row.fetchOne(db, sql: "SELECT run_requested_at, schedule_json, zone, enabled, file_path, file_summary, proposed_at FROM routines WHERE id = ?", arguments: [id]) else {
            let columns = definition + owned + file + proposal + [("created_at", created), ("updated_at", updated), ("run_requested_at", requested)]
            let arguments: [(any DatabaseValueConvertible)?] = [id] + columns.map(\.1)
            try db.execute(sql: "INSERT INTO routines (id, \(columns.map(\.0).joined(separator: ", "))) VALUES (?, \(databaseQuestionMarks(count: columns.count)))", arguments: StatementArguments(arguments))
            if !theirs.isEmpty { try SyncStore.setClocks(theirs, of: key, in: db) }
            return .applied(touched: [id])
        }
        let definitionWins = FieldClocks.wins("definition", theirs, over: mine, from: record.string("originDevice"), against: try SyncStore.deviceID(in: db))
        if definitionWins { try SyncStore.setClocks(mine.merging(["definition": theirs["definition"] ?? 0]) { $1 }, of: key, in: db) }
        var changes: [(String, (any DatabaseValueConvertible)?)] = definitionWins ? definition + [("updated_at", updated)] : []
        #if os(macOS)
        let heldFile = (held["file_path"] as String?) != nil
        if heldFile { changes = changes.filter { Self.switchColumns.contains($0.0) } }
        #else
        changes += owned + file
        if record.string("fileHash") != nil, !definitionWins { changes += definition.filter { $0.0 != "enabled" } }
        #endif
        if let proposed = record.date("proposedAt"), proposed > (held["proposed_at"] as Date? ?? .distantPast) { changes += proposal }
        if let requested, requested > (held["run_requested_at"] as Date? ?? .distantPast) { changes.append(("run_requested_at", requested)) }
        if !changes.isEmpty {
            let arguments: [(any DatabaseValueConvertible)?] = changes.map(\.1) + [id]
            try db.execute(sql: "UPDATE routines SET \(changes.map { "\($0.0) = ?" }.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(arguments))
        }
        #if os(macOS)
        // The next time is the Mac's to compute, and the quiet apply would not tell iCloud, so it is queued here.
        // A routine defined by a file keeps the schedule its file gave it, and one whose file has errors never gets a next time from the switch.
        let (usedSchedule, usedZone) = heldFile ? (held["schedule_json"] as String, held["zone"] as String?) : (schedule, record.string("zone"))
        let broken = (held["file_summary"] as String?).flatMap { try? Self.decoder.decode(RoutineFileSummary.self, from: Data($0.utf8)) }?.isBroken == true
        if definitionWins, (held["schedule_json"] as String) != usedSchedule || (held["zone"] as String?) != usedZone || (held["enabled"] as Bool) != enabled,
           let parsed = try? Self.decoder.decode(RoutineSchedule.self, from: Data(usedSchedule.utf8)) {
            let zone = usedZone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent
            let next = enabled && !broken ? parsed.next(after: .now, in: zone) : nil
            try db.execute(sql: """
                UPDATE routines SET next_at = ?, computed_zone = ?, status = CASE WHEN ? IS NOT NULL THEN 'open' ELSE status END,
                    completed_at = CASE WHEN ? IS NOT NULL THEN NULL ELSE completed_at END, notified_at = CASE WHEN ? IS NOT NULL THEN NULL ELSE notified_at END WHERE id = ?
                """, arguments: [next, usedZone == nil ? TimeZone.autoupdatingCurrent.identifier : nil, next, next, next, id])
            try SyncOutbox.enqueue([SyncKey(.routine, record.recordID.recordName)], in: db)
        }
        #endif
        return .applied(touched: [id])
    }

    #if os(macOS)
    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()
    #endif

    /// A routine deleted on another device takes its runs with it, so a run of its still going would be left with no record. Its tasks are named in `rickRoutineTasksOrphaned` for the Mac to stop.
    /// A routine defined by a file on this Mac is not deleted by a record: a phone cannot delete a file.
    public func remove(_ key: SyncKey, in db: Database) throws {
        let id = String(key.name.dropFirst(Self.prefix.count))
        #if os(macOS)
        if try String.fetchOne(db, sql: "SELECT file_path FROM routines WHERE id = ?", arguments: [id]) != nil { return }
        #endif
        let live = try String.fetchAll(db, sql: "SELECT u.task_id FROM routine_runs u JOIN tasks t ON t.id = u.task_id WHERE u.routine_id = ? AND t.status IN ('queued', 'running', 'waiting', 'needsApproval', 'needsInput', 'paused')", arguments: [id])
        try db.execute(sql: "DELETE FROM routines WHERE id = ?", arguments: [id])
        if !live.isEmpty { NotificationCenter.default.post(name: .rickRoutineTasksOrphaned, object: nil, userInfo: ["tasks": live]) }
    }

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        let fileBacked = local.string("fileHash") != nil || server.string("fileHash") != nil
        if FieldClocks.wins("definition", FieldClocks.decode(local), over: FieldClocks.decode(server), from: local.string("originDevice"), against: server.string("originDevice")) {
            for field in Self.definitionKeys where !fileBacked || Self.switchKeys.contains(field) { server.take(field, from: local) }
            server.set("originDevice", local.string("originDevice"))
        }
        #if os(macOS)
        for field in Self.macKeys { server.take(field, from: local) }
        if local.string("fileHash") != nil { for field in Self.definitionKeys where !Self.switchKeys.contains(field) { server.take(field, from: local) } }
        #endif
        if let proposed = local.date("proposedAt"), proposed > (server.date("proposedAt") ?? .distantPast) { for field in ["proposedText", "proposedBase", "proposedAt"] { server.take(field, from: local) } }
        if let requested = local.date("runRequestedAt"), requested > (server.date("runRequestedAt") ?? .distantPast) { server.take("runRequestedAt", from: local) }
        return server
    }
}

extension RoutineCodec: SyncChangeSink {
    /// After the apply commits: tells the schedule, and starts every run the phone asked for that the Mac has not handled. O(touched routines).
    public func synced(_ keys: Set<SyncKey>) async {
        let ids = keys.filter { $0.type == .routine }.map { String($0.name.dropFirst(Self.prefix.count)) }
        guard !ids.isEmpty else { return }
        await onScheduleChanged()
        let asked = (try? await database.reader.read { db in
            try String.fetchAll(db, sql: """
                SELECT id FROM routines WHERE id IN (\(databaseQuestionMarks(count: ids.count))) AND run_requested_at IS NOT NULL
                  AND (run_handled_at IS NULL OR run_requested_at > run_handled_at)
                """, arguments: StatementArguments(ids))
        }) ?? []
        for id in asked { await onRunRequested(id) }
        let proposed = (try? await database.reader.read { db in
            try String.fetchAll(db, sql: """
                SELECT id FROM routines WHERE id IN (\(databaseQuestionMarks(count: ids.count))) AND proposed_at IS NOT NULL AND (proposed_handled_at IS NULL OR proposed_at > proposed_handled_at)
                """, arguments: StatementArguments(ids))
        }) ?? []
        for id in proposed { await onProposal(id) }
    }
}

/// `routine_runs` rows as `RoutineRun` records. Append-only: a run is identified by its routine and slot, so a second save of the same run changes nothing, and only the Mac writes them.
public struct RoutineRunCodec: RecordCodec {
    private static let prefix = "run-"

    public init() {}
    public var type: SyncType { .routineRun }

    /// `run-<routine id>-<slot as epoch seconds>`: the slot is what follows the last hyphen.
    private static func parts(of name: String) -> (routine: String, slot: String)? {
        let rest = name.dropFirst(prefix.count)
        guard let dash = rest.lastIndex(of: "-"), Int(rest[rest.index(after: dash)...]) != nil else { return nil }
        return (String(rest[..<dash]), String(rest[rest.index(after: dash)...]))
    }

    private static let match = "routine_id = ? AND strftime('%s', slot_at) = ?"

    public func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome {
        guard let (routine, slot) = Self.parts(of: key.name),
              let row = try Row.fetchOne(db, sql: "SELECT slot_at, started_at, kind, note, task_id, summary, read, skip, device, verdict, attempt FROM routine_runs WHERE \(Self.match)", arguments: [routine, slot]) else { return .gone }
        let parent = SyncKey(.routine, SyncName.routine(routine))
        guard try SyncStore.isSent(parent, in: db) else { return .wait }
        record.set("routine", CKRecord.Reference(recordID: parent.recordID, action: .deleteSelf))
        record.set("slotAt", row["slot_at"] as Date)
        record.set("startedAt", row["started_at"] as Date)
        record.set("kind", row["kind"] as String)
        record.set("note", row["note"] as String)
        record.set("taskId", row["task_id"] as String?)
        record.set("summary", row["summary"] as String?)
        record.set("read", (row["read"] as Bool) ? 1 : 0)
        record.set("skip", row["skip"] as String?)
        record.set("device", row["device"] as String?)
        record.set("verdict", row["verdict"] as String?)
        record.set("attempt", row["attempt"] as Int)
        if record.recordChangeTag == nil {
            record.set("originDevice", try SyncStore.deviceID(in: db))
            record.set("schemaVersion", 1)
        }
        return .send
    }

    /// A run whose routine has not arrived is left out: a run is history, and the routine's own record is what the phone lists.
    public func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome {
        guard let (routine, slot) = Self.parts(of: record.recordID.recordName), let slotAt = record.date("slotAt"), let startedAt = record.date("startedAt"), let kind = record.string("kind"),
              try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routines WHERE id = ?)", arguments: [routine]) == true else { return .ignored }
        let read = (record.int("read") ?? 1) != 0, summary = record.string("summary"), verdict = record.string("verdict")
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routine_runs WHERE \(Self.match))", arguments: [routine, slot]) != true {
            try db.execute(sql: "INSERT INTO routine_runs (routine_id, slot_at, started_at, kind, note, task_id, summary, read, skip, device, verdict, attempt) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                           arguments: [routine, slotAt, startedAt, kind, record.string("note") ?? "", record.string("taskId"), summary, read, record.string("skip"), record.string("device"), verdict, record.int("attempt") ?? 0])
        } else {
            // A result and a read mark only grow. The rest follows the record only when another device claimed the slot, since this device's own row is the one it keeps up to date.
            try db.execute(sql: "UPDATE routine_runs SET read = CASE WHEN skip = 'otherDevice' THEN ? ELSE MAX(read, ?) END, summary = COALESCE(summary, ?), verdict = COALESCE(verdict, ?) WHERE \(Self.match)", arguments: [read, read, summary, verdict, routine, slot])
            if record.string("device") != nil {
                try db.execute(sql: "UPDATE routine_runs SET kind = ?, note = ?, task_id = ?, skip = ?, device = ?, attempt = ? WHERE \(Self.match)",
                               arguments: [kind, record.string("note") ?? "", record.string("taskId"), record.string("skip"), record.string("device"), record.int("attempt") ?? 0, routine, slot])
            }
        }
        return .applied(touched: [routine])
    }

    public func remove(_ key: SyncKey, in db: Database) throws {
        guard let (routine, slot) = Self.parts(of: key.name) else { return }
        try db.execute(sql: "DELETE FROM routine_runs WHERE \(Self.match)", arguments: [routine, slot])
    }

    public func merge(local: CKRecord, server: CKRecord) -> CKRecord {
        // A slot this device gave up to another one was marked read here, and that is no reading of the other device's result.
        if local.int("read") == 1, local.string("skip") != RunSkip.otherDevice.rawValue { server.set("read", 1) }
        for field in ["summary", "verdict"] where server.string(field) == nil { if let value = local.string(field) { server.set(field, value) } }
        return server
    }
}
