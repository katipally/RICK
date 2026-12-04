import Foundation
import GRDB
import RCore

/// Where a run of a routine's steps stands, kept after every step so a run waiting on an approval outlives a quit. Local to this Mac, never synced.
public struct StepRunRecord: Sendable, Equatable {
    public enum State: String, Sendable { case running, awaiting, done, failed, declined }

    public var runID: Int64
    public var routineID: String
    public var taskID: TaskID
    public var fileHash: String
    public var state: State
    /// The index of the next step to run.
    public var cursor: Int
    public var outputs: StepOutputs
    public var awaitingStep: String?
    public var token: String?
    public var expiresAt: Date?

    public init(runID: Int64, routineID: String, taskID: TaskID, fileHash: String, state: State, cursor: Int, outputs: StepOutputs, awaitingStep: String? = nil, token: String? = nil, expiresAt: Date? = nil) {
        self.runID = runID; self.routineID = routineID; self.taskID = taskID; self.fileHash = fileHash; self.state = state; self.cursor = cursor
        self.outputs = outputs; self.awaitingStep = awaitingStep; self.token = token; self.expiresAt = expiresAt
    }
}

public actor StepRunStore {
    private let writer: any DatabaseWriter
    private static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = .sortedKeys; return encoder }()
    private static let decoder: JSONDecoder = { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }()

    public init(database: RickDatabase) { writer = database.writer }

    /// Starts recording a run, or starts it over when a retry reuses the run. The run row must exist.
    public func begin(run: Int64, routine: String, task: TaskID, fileHash: String, outputs: StepOutputs, now: Date) async throws {
        let json = try Self.json(outputs)
        try await writer.shieldedWrite { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO routine_step_runs (run_id, routine_id, task_id, file_hash, state, cursor, outputs_json, updated_at) VALUES (?, ?, ?, ?, 'running', 0, ?, ?)
                """, arguments: [run, routine, task, fileHash, json, now])
        }
    }

    public func save(run: Int64, cursor: Int, outputs: StepOutputs, now: Date) async throws {
        let json = try Self.json(outputs)
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_step_runs SET state = 'running', cursor = ?, outputs_json = ?, awaiting_step = NULL, token = NULL, expires_at = NULL, updated_at = ? WHERE run_id = ?", arguments: [cursor, json, now, run])
        }
    }

    /// Marks the run as waiting on `step` for an answer until `expiresAt`. `token` is unique, so it names the run on the card.
    public func park(run: Int64, step: String, token: String, expiresAt: Date) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_step_runs SET state = 'awaiting', awaiting_step = ?, token = ?, expires_at = ? WHERE run_id = ?", arguments: [step, token, expiresAt, run])
        }
    }

    public func finish(run: Int64, _ state: StepRunRecord.State) async throws {
        try await writer.shieldedWrite { db in
            try db.execute(sql: "UPDATE routine_step_runs SET state = ?, awaiting_step = NULL, token = NULL, expires_at = NULL WHERE run_id = ?", arguments: [state.rawValue, run])
        }
    }

    public func record(run: Int64) async throws -> StepRunRecord? {
        try await writer.shieldedRead { db in try Row.fetchOne(db, sql: "SELECT * FROM routine_step_runs WHERE run_id = ?", arguments: [run]).flatMap(Self.decode) }
    }

    /// Every run waiting on an answer, soonest to expire first. O(waiting runs) on `routine_step_runs_awaiting`.
    public func awaiting() async throws -> [StepRunRecord] {
        try await writer.shieldedRead { db in
            try Row.fetchAll(db, sql: "SELECT * FROM routine_step_runs WHERE state = 'awaiting' ORDER BY expires_at", arguments: []).compactMap(Self.decode)
        }
    }

    private static func json(_ outputs: StepOutputs) throws -> String { String(decoding: try encoder.encode(outputs), as: UTF8.self) }

    /// A row whose state or outputs do not decode reads as no record.
    private static func decode(_ row: Row) -> StepRunRecord? {
        guard let state = StepRunRecord.State(rawValue: row["state"]), let outputs = try? decoder.decode(StepOutputs.self, from: Data((row["outputs_json"] as String).utf8)) else { return nil }
        return StepRunRecord(runID: row["run_id"], routineID: row["routine_id"], taskID: row["task_id"], fileHash: row["file_hash"], state: state, cursor: row["cursor"], outputs: outputs,
                             awaitingStep: row["awaiting_step"], token: row["token"], expiresAt: row["expires_at"])
    }
}
