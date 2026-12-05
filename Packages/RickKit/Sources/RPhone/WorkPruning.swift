import Foundation
import GRDB
import RHome
import RStore
import RSync

/// Bounded cleanup of the work records (D4). Every pass deletes at most a fixed number of rows per kind, oldest first by the database's own order, so a large backlog is worked off over the next runs.
public enum WorkPruning {
    private static let stepsAfter: TimeInterval = 14 * 86_400, tasksAfter: TimeInterval = 30 * 86_400, noticesAfter: TimeInterval = 2 * 86_400, presenceAfter: TimeInterval = 90 * 86_400
    private static let rows = 200, stepRows = 1_000
    private static let finished = "state IN ('done', 'failed', 'cancelled')"

    /// Called once per launch and, on a Mac, from `PresencePublisher.changed()` when the last pass is over a day old. Deleted rows are queued as deletes, which iCloud applies to their children.
    public static func run(database: RickDatabase, sync: any Syncing, now: Date = .now) async {
        do {
            let keys = try await database.writer.mappedWrite { db in try prune(in: db, now: now) }
            await sync.enqueue(keys)
        } catch {
            RickLog.error("Could not prune work records: \(RickLog.kind(error), privacy: .public)")
        }
    }

    /// One transaction. O(rows deleted) plus one scan of `mac_task`, `approval_prompt` and `presence`, which the caps above and the pruning itself keep to a few hundred rows.
    private static func prune(in db: Database, now: Date) throws -> [SyncKey] {
        var keys: [SyncKey] = []

        let stepCutoff = now.addingTimeInterval(-stepsAfter)
        let steps = try Row.fetchAll(db, sql: "SELECT task_id, n FROM mac_step WHERE task_id IN (SELECT id FROM mac_task WHERE \(finished) AND updated_at < ?) LIMIT ?", arguments: [stepCutoff, stepRows])
        for step in steps {
            let (task, n): (String, Int) = (step["task_id"], step["n"])
            try db.execute(sql: "DELETE FROM mac_step WHERE task_id = ? AND n = ?", arguments: [task, n])
            keys.append(SyncKey(.macStep, SyncName.step(task: task, n: n)))
        }

        let old = now.addingTimeInterval(-tasksAfter)
        for task in try Row.fetchAll(db, sql: "SELECT id, engine_task FROM mac_task WHERE \(finished) AND updated_at < ? LIMIT ?", arguments: [old, rows]) {
            let id: String = task["id"]
            try db.execute(sql: "DELETE FROM mac_step WHERE task_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM mac_task WHERE id = ?", arguments: [id])
            if let engine: String = task["engine_task"] { try db.execute(sql: "DELETE FROM sync_state WHERE key = ?", arguments: ["relay.cursor." + engine]) }
            keys.append(SyncKey(.macTask, SyncName.task(id)))
        }

        for id in try String.fetchAll(db, sql: "SELECT id FROM approval_prompt WHERE expires_at < ? LIMIT ?", arguments: [old, rows]) {
            try db.execute(sql: "DELETE FROM approval_prompt WHERE id = ?", arguments: [id])
            keys.append(SyncKey(.approvalPrompt, SyncName.approval(id)))
        }

        let noticeCutoff = now.addingTimeInterval(-noticesAfter), prefix = WorkNotice.stateKey("")
        let drafts = try Row.fetchAll(db, sql: "SELECT key, value FROM sync_state WHERE key >= ? AND key < ? LIMIT ?", arguments: [prefix, String(prefix.dropLast()) + "/", rows])
        for draft in drafts {
            let name: String = draft["key"]
            guard (try? JSONDecoder().decode(WorkNotice.self, from: draft["value"]))?.createdAt ?? .distantPast < noticeCutoff else { continue }
            try db.execute(sql: "DELETE FROM sync_state WHERE key = ?", arguments: [name])
            keys.append(SyncKey(.notice, SyncName.notice(String(name.dropFirst(prefix.count)))))
        }

        for device in try String.fetchAll(db, sql: "SELECT device FROM presence WHERE heartbeat_at < ? LIMIT ?", arguments: [now.addingTimeInterval(-presenceAfter), rows]) {
            try db.execute(sql: "DELETE FROM presence WHERE device = ?", arguments: [device])
            try db.execute(sql: "DELETE FROM mac_connections WHERE device = ?", arguments: [device])
            keys += [SyncKey(.presence, SyncName.presence(device: device)), SyncKey(.connectionsSnapshot, SyncName.connectionsSnapshot(device: device))]
        }

        for (marker, name, type) in [(MacPreferenceDraft.stateKey(""), SyncName.macPreference(device: ""), SyncType.macPreference), (ConnectionsRequestDraft.stateKey(""), SyncName.connectionsRequest(device: ""), SyncType.connectionsRequest)] {
            try db.execute(sql: """
                DELETE FROM sync_state WHERE key >= ? AND key < ? AND substr(key, ?) NOT IN (SELECT device FROM presence)
                    AND ? || substr(key, ?) NOT IN (SELECT record_name FROM sync_record WHERE record_type = ?)
                """, arguments: [marker, String(marker.dropLast()) + "/", marker.count + 1, name, marker.count + 1, type.rawValue])
        }
        return keys
    }
}
