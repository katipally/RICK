import Foundation

public struct AgentTaskVerification: Codable, Sendable, Equatable {
    public let satisfied: Bool
    public let evidence: String
    public let checkedAt: Date
}

public struct TaskRecord: Codable, Sendable, Identifiable, Equatable {
    /// Origin of the task each main-chat turn creates. Task lists for workers leave these out.
    public static let chatOrigin = "chat"
    public let id: TaskID
    public let origin: String
    /// Set on a sub-agent's task. `rootID` is the chat or task at the top of the tree, so cancelling or auditing a tree is one lookup.
    public let parentID: TaskID?
    public let rootID: TaskID?
    public let goal: String
    public var status: TaskStatus
    public var outcome: TaskOutcome?
    public var progress: String
    public var report: String
    public var attempts: Int
    /// Automatic reruns after a crash in the current attempt. One is allowed.
    public var restarts: Int
    public var pendingTool: String?
    /// Set before the first outward-acting tool call of an attempt, so a crash during the call still counts.
    public var outwardAt: Date?
    public var verification: AgentTaskVerification?
    public var lastSeq: UInt64
    public let createdAt: Date
    public var updatedAt: Date

    public init(id: TaskID = UUID().uuidString, origin: String = "subagent", goal: String, status: TaskStatus = .running, outcome: TaskOutcome? = nil,
                progress: String = "No action dispatched yet.", report: String = "", attempts: Int = 1, restarts: Int = 0, pendingTool: String? = nil,
                outwardAt: Date? = nil, verification: AgentTaskVerification? = nil, lastSeq: UInt64 = 0, createdAt: Date = .now, updatedAt: Date = .now, parentID: TaskID? = nil, rootID: TaskID? = nil) {
        self.id = id; self.origin = origin; self.parentID = parentID; self.rootID = rootID; self.goal = goal; self.status = status; self.outcome = outcome; self.progress = progress; self.report = report
        self.attempts = attempts; self.restarts = restarts; self.pendingTool = pendingTool; self.outwardAt = outwardAt; self.verification = verification
        self.lastSeq = lastSeq; self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    /// A task still `running` at launch lost its process. With no outward action it reruns once; after one, or any outward action, it is failed and never repeated.
    public mutating func recoverAfterCrash(now: Date = .now) -> [RickEvent] {
        guard status == .running else { return [] }
        pendingTool = nil; updatedAt = now
        // A sub-agent never reruns alone: its parent decides whether to delegate again.
        if outwardAt == nil, restarts == 0, parentID == nil {
            status = .queued; restarts = 1
            progress = "Rick restarted before this task acted outside the app. Check what is already done before acting."
            return [.taskStatus(status: .queued, reason: "restarted"), .notice(text: progress)]
        }
        status = .failed; outcome = .interrupted
        progress = "This task lacks verified completion. Some actions may have completed. Observe current app state before continuing."
        return [.taskStatus(status: .failed, reason: TaskOutcome.interrupted.rawValue), .failed(message: progress)]
    }
}

/// Task state lives in the store, not in files. Checkpoints hold intent and progress, never runnable actions, UI refs, or images.
/// Recovery follows the restart policy in `TaskRecord.recoverAfterCrash`. A new user turn and fresh app approvals are needed to resume.
public actor AgentTaskJournal {
    private let store: any TaskStoring
    public init(store: any TaskStoring) { self.store = store }

    public func recoverInterrupted() async throws { try await store.recoverInterrupted() }
    public func list(limit: Int = 20) async throws -> [TaskRecord] { try await store.recent(limit: min(max(limit, 1), 2000), excluding: TaskRecord.chatOrigin) }
    public func read(_ id: String) async throws -> TaskRecord {
        guard let record = try await store.task(id) else { throw SoftFailure("Use an exact task checkpoint ID from the task list.") }
        return record
    }
    /// A new task with `parent` is a sub-agent. Sub-agents are one level deep, so a parent that is itself one is refused.
    public func start(goal: String, resuming id: String? = nil, parent: TaskID? = nil) async throws -> TaskRecord {
        if let id {
            return try await modify(id) { record in
                guard record.status != .running, record.status != .completed else {
                    throw SoftFailure("This task is already running or completed. Inspect its report before starting a new task.")
                }
                // A model cannot replace the durable goal by supplying a different task alongside its ID.
                if record.status != .queued { record.restarts = 0 }
                record.status = .running; record.outcome = nil; record.attempts += 1
                record.pendingTool = nil; record.outwardAt = nil; record.verification = nil; record.updatedAt = .now
                return [.taskStatus(status: .running, reason: "resumed"), .turnStarted(attempt: record.attempts)]
            }
        }
        guard !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, goal.count <= 6000 else {
            throw SoftFailure("Provide a task up to 6,000 characters.")
        }
        var record = TaskRecord(goal: goal)
        if let parent, let above = try await store.task(parent) {
            guard above.parentID == nil else { throw SoftFailure("A sub-agent cannot start another sub-agent.") }
            record = TaskRecord(id: record.id, goal: goal, parentID: parent, rootID: above.rootID ?? parent)
        }
        return try await store.create(record, events: [.taskCreated(goal: goal, origin: record.origin), .taskStatus(status: .running, reason: nil), .turnStarted(attempt: 1)])
    }
    /// Any tool above `read` may change the world, so it is recorded before the call and a crash inside it is never rerun.
    public func beginTool(id: String, name: String, risk: Risk, progress: String) async throws {
        _ = try await modify(id) { record in
            guard record.status == .running else { return [] }
            record.pendingTool = name; record.progress = String(progress.prefix(1000)); record.updatedAt = .now
            if risk.isOutward, record.outwardAt == nil { record.outwardAt = .now }
            return [.toolStarted(name: name, risk: risk)]
        }
    }
    /// One checkpoint per finished tool call.
    public func endTool(id: String, name: String, progress: String) async throws {
        _ = try await modify(id) { record in
            guard record.status == .running else { return [] }
            record.pendingTool = nil; record.progress = String(progress.prefix(1000)); record.updatedAt = .now
            return [.toolFinished(name: name), .checkpoint(progress: record.progress)]
        }
    }
    public func finish(id: String, outcome: TaskOutcome, report: String, verification: AgentTaskVerification? = nil) async throws {
        _ = try await modify(id) { record in
            guard record.status == .running else { return [] }
            // A finished text stream is not a completed task, including for older callers.
            let age = verification.map { Date.now.timeIntervalSince($0.checkedAt) }
            let verified = verification?.satisfied == true && !(verification?.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                && (age.map { $0 >= 0 && $0 <= 30 } ?? false)
            let final: TaskOutcome = outcome == .completed && !verified ? .needsReview : outcome
            record.status = final.status; record.outcome = final; record.pendingTool = nil
            record.verification = verification
            record.report = String(report.prefix(4000)); record.updatedAt = .now
            var events: [RickEvent] = record.report.isEmpty ? [] : [.textSnapshot(text: record.report)]
            events += [.turnEnded(status: record.status, outcome: final), .taskStatus(status: record.status, reason: final.rawValue)]
            if final == .failed { events.append(.failed(message: record.report)) }
            return events
        }
    }

    /// Imports the JSON tasks the journal used to keep in `directory`. Files stay in place, IDs already stored or pruned are skipped, so it is safe on every launch.
    @discardableResult
    public func importLegacy(from directory: URL) async throws -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return 0 }
        var records: [TaskRecord] = []
        for file in files.prefix(2000) where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: id)?.uuidString == id, try await !store.knows(id) else { continue }
            if let record = Self.legacyRecord(at: file, id: id) { records.append(record) }
        }
        return records.isEmpty ? 0 : try await store.importRecords(records)
    }

    private func modify(_ id: String, _ change: @escaping @Sendable (inout TaskRecord) throws -> [RickEvent]) async throws -> TaskRecord {
        guard let record = try await store.update(id, change) else { throw SoftFailure("Use an exact task checkpoint ID from the task list.") }
        return record
    }

    private struct Legacy: Decodable {
        enum Status: String, Decodable { case running, completed, interrupted, failed, cancelled, needsReview }
        let id: String, goal: String, status: Status, progress: String, report: String, attempts: Int
        let createdAt: Date, updatedAt: Date
        let verification: AgentTaskVerification?
    }

    private static func legacyRecord(at file: URL, id: String) -> TaskRecord? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? .max) <= 65536,
              let data = try? Data(contentsOf: file), let old = try? JSONDecoder().decode(Legacy.self, from: data), old.id == id else { return nil }
        let outcome: TaskOutcome, progress: String
        switch old.status {
        case .completed where old.verification?.satisfied == true: (outcome, progress) = (.completed, old.progress)
        case .running, .completed: (outcome, progress) = (old.status == .running ? .interrupted : .needsReview, "This task lacks verified completion. Some actions may have completed. Observe current app state before continuing.")
        case .interrupted: (outcome, progress) = (.interrupted, old.progress)
        case .failed: (outcome, progress) = (.failed, old.progress)
        case .cancelled: (outcome, progress) = (.cancelled, old.progress)
        case .needsReview: (outcome, progress) = (.needsReview, old.progress)
        }
        return TaskRecord(id: id, goal: old.goal, status: outcome.status, outcome: outcome, progress: progress, report: old.report, attempts: old.attempts,
                          verification: old.verification, createdAt: old.createdAt, updatedAt: old.updatedAt)
    }
}
