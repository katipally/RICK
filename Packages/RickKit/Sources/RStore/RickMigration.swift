import Foundation
import GRDB
import RHome

/// One-time move from `Application Support/Rick` into `~/.rick`. Safe to run on every launch.
/// The old database and installed skills are left in place. Settings are read before the new database's migrations drop the `setting` table.
public enum RickMigration {
    /// Returns the live database. If copying fails, the old database stays in use so no chats are hidden.
    /// `@concurrent`: the folder creation and file checks block, and a plain async function would run them on the caller's actor, the main one at launch.
    @concurrent public static func run(home: RickHome, legacy: URL = RickHome.legacyDirectory) async throws -> RickDatabase {
        try home.prepare()
        var directory = home.data
        var keepsSettingTable = false
        let source = legacy.appendingPathComponent(RickHome.databaseName)
        if !FileManager.default.fileExists(atPath: home.database.path), FileManager.default.fileExists(atPath: source.path) {
            do {
                try await copyDatabase(from: source, to: home.database)
                RickLog.notice("Copied chats from \(source.path) to \(home.database.path)")
                copySkills(from: legacy.appendingPathComponent("Skills", isDirectory: true), to: home.skills)
            } catch {
                RickLog.error("Could not copy chats to \(home.database.path), continuing with \(source.path): \(error.localizedDescription)")
                directory = legacy
                keepsSettingTable = true
            }
        }
        await importSettings(from: directory.appendingPathComponent(RickHome.databaseName), home: home)
        return try await RickDatabase.open(directory: directory, keepsSettingTable: keepsSettingTable)
    }

    private static func copySkills(from source: URL, to destination: URL) {
        let fm = FileManager.default
        for skill in (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? [] where !fm.fileExists(atPath: destination.appendingPathComponent(skill.lastPathComponent).path) {
            do { try fm.copyItem(at: skill, to: destination.appendingPathComponent(skill.lastPathComponent)) }
            catch { RickLog.error("Could not copy skill \(skill.lastPathComponent): \(error.localizedDescription)") }
        }
    }

    /// SQLite online backup includes WAL contents; the copy becomes visible only once complete.
    /// The source is opened read-write because a read-only WAL connection cannot create a missing `-shm`; it is only read.
    private static func copyDatabase(from source: URL, to destination: URL) async throws {
        let partial = destination.appendingPathExtension("partial")
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: partial.path + suffix) }
        do {
            try await RickDatabase.offCooperativePool {
                try DatabaseQueue(path: source.path, configuration: RickDatabase.configuration).backup(to: DatabaseQueue(path: partial.path, configuration: RickDatabase.configuration))
            }
            try fm.moveItem(at: partial, to: destination)
        } catch {
            for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: partial.path + suffix) }
            throw error
        }
    }

    private static func settingRows(in file: URL) async throws -> [(key: String, valueJson: String)] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try await RickDatabase.offCooperativePool {
            try DatabaseQueue(path: file.path, configuration: RickDatabase.configuration).read { db in
                guard try db.tableExists("setting") else { return [] }
                return try Row.fetchAll(db, sql: "SELECT key, value_json FROM setting").compactMap { row in
                    do { return (key: try row.decode(forColumn: "key"), valueJson: try row.decode(forColumn: "value_json")) }
                    catch { RickLog.error("Skipped unreadable setting: \(error.localizedDescription)"); return nil }
                }
            }
        }
    }

    private static func importSettings(from file: URL, home: RickHome) async {
        let needsSettings = !FileManager.default.fileExists(atPath: home.settings.path)
        let needsMCP = !FileManager.default.fileExists(atPath: home.mcp.path)
        guard needsSettings || needsMCP else { return }
        do {
            let rows = try await settingRows(in: file)
            if needsSettings, rows.contains(where: { $0.key != "mcp_servers" }) {
                do {
                    let values = rows.filter { $0.key != "mcp_servers" }.compactMap { row in
                        (try? JSONSerialization.jsonObject(with: Data(row.valueJson.utf8), options: .fragmentsAllowed)).map { (row.key, $0) }
                    }
                    let settings = try RickSettings.decode(JSONSerialization.data(withJSONObject: Dictionary(uniqueKeysWithValues: values)))
                    try settings.encoded().write(to: home.settings, options: .atomic)
                    RickLog.notice("Moved settings to \(home.settings.path)")
                } catch { RickLog.error("Could not move settings to \(home.settings.path): \(error.localizedDescription)") }
            }
            if needsMCP, let row = rows.first(where: { $0.key == "mcp_servers" }) {
                do {
                    let legacy = try JSONSerialization.jsonObject(with: Data(row.valueJson.utf8)) as? [[String: Any]] ?? []
                    var servers: [String: Any] = [:]
                    for var entry in legacy {
                        guard let name = entry.removeValue(forKey: "name") as? String else { continue }
                        entry["transport"] = nil
                        if entry["enabled"] as? Bool == true { entry["enabled"] = nil }
                        servers[name] = entry.filter { !isEmpty($0.value) }
                    }
                    try JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                        .write(to: home.mcp, options: .atomic)
                    RickLog.notice("Moved \(servers.count) MCP servers to \(home.mcp.path)")
                } catch { RickLog.error("Could not move MCP servers to \(home.mcp.path): \(error.localizedDescription)") }
            }
        } catch { RickLog.error("Could not read old settings: \(error.localizedDescription)") }
    }

    private static func isEmpty(_ value: Any) -> Bool {
        (value as? String)?.isEmpty == true || (value as? [Any])?.isEmpty == true || (value as? [String: Any])?.isEmpty == true
    }
}
