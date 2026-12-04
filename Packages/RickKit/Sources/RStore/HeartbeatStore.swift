import Foundation
import GRDB

/// When each heartbeat task last ran, so a task is due again only after its own interval. Local to this Mac, never synced.
public actor HeartbeatStore {
    private let writer: any DatabaseWriter

    public init(database: RickDatabase) { writer = database.writer }

    /// Nil for a task that never ran, which counts as due.
    public func lastRun(of task: String) async throws -> Date? {
        try await writer.shieldedRead { db in try Date.fetchOne(db, sql: "SELECT last_run_at FROM heartbeat_tasks WHERE name = ?", arguments: [task]) }
    }

    /// O(tasks).
    public func markRun(_ tasks: [String], at: Date) async throws {
        try await writer.shieldedWrite { db in
            for task in tasks {
                try db.execute(sql: "INSERT INTO heartbeat_tasks (name, last_run_at) VALUES (?, ?) ON CONFLICT (name) DO UPDATE SET last_run_at = excluded.last_run_at", arguments: [task, at])
            }
        }
    }
}
