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
    /// `approval_mode`, `sentinel_*`), voice, notch, browser and shortcut keys, sources, `phone_enabled`, and the Mac hardware
    /// keys `stay_reachable` and `lid_awake` (those travel as a `MacPreference`). A key added later syncs nothing until it is listed here.
    static let syncedKeys = [
        "model", "cloud_consent", "cloud_base_urls", "reasoning_effort", "image_output", "image_output_models", "custom_instructions", "memory_suggestions",
        "learn_automatically", "turn_usage_limit", "daily_usage_limit", "unattended_usage_limit", "notify_task_updates", "proactive",
        "spend_monthly_cap",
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
