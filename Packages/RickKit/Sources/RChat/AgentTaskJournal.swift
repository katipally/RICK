import Foundation

public struct AgentTaskVerification: Codable, Sendable, Equatable {
    public let satisfied: Bool
    public let evidence: String
    public let checkedAt: Date
}

public struct AgentTaskCheckpoint: Codable, Sendable, Identifiable, Equatable {
    public enum Status: String, Codable, Sendable { case running, completed, interrupted, failed, cancelled, needsReview }
    public let id: String
    public let goal: String
    public var status: Status
    public var progress: String
    public var report: String
    public var attempts: Int
    public let createdAt: Date
    public var updatedAt: Date
    public var verification: AgentTaskVerification?
}

/// Atomic, private checkpoints contain intent and progress, never runnable actions, UI refs, or images.
/// Recovery changes status only. A new user turn and fresh app approvals are needed to resume.
public actor AgentTaskJournal {
    private let directory: URL
    public init(directory: URL) { self.directory = directory }

    public func recoverInterrupted() throws {
        for var record in try list(limit: 2000) where record.status == .running || (record.status == .completed && record.verification?.satisfied != true) {
            record.status = record.status == .running ? .interrupted : .needsReview
            record.progress = "This task lacks verified completion. Some actions may have completed. Observe current app state before continuing."
            record.updatedAt = .now
            try write(record)
        }
    }
    public func list(limit: Int = 20) throws -> [AgentTaskCheckpoint] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .prefix(2000).compactMap { try? read($0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.updatedAt > $1.updatedAt }.prefix(min(max(limit, 1), 2000)).map { $0 }
    }
    public func start(goal: String, resuming id: String? = nil) throws -> AgentTaskCheckpoint {
        var record: AgentTaskCheckpoint
        if let id {
            record = try read(id)
            guard record.status != .running, record.status != .completed else {
                throw SoftFailure("This task is already running or completed. Inspect its report before starting a new task.")
            }
            // A model cannot replace the durable goal by supplying a different task alongside its ID.
            record.status = .running; record.attempts += 1; record.updatedAt = .now
            record.verification = nil
        } else {
            guard !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, goal.count <= 6000 else {
                throw SoftFailure("Provide a task up to 6,000 characters.")
            }
            record = AgentTaskCheckpoint(id: UUID().uuidString, goal: goal, status: .running,
                progress: "No action dispatched yet.", report: "", attempts: 1, createdAt: .now, updatedAt: .now)
        }
        try write(record)
        return record
    }
    public func progress(id: String, _ text: String) throws {
        var record = try read(id)
        guard record.status == .running else { return }
        record.progress = String(text.prefix(1000)); record.updatedAt = .now
        try write(record)
    }
    public func finish(id: String, status: AgentTaskCheckpoint.Status, report: String, verification: AgentTaskVerification? = nil) throws {
        var record = try read(id)
        guard record.status == .running else { return }
        // A finished text stream is not a completed task, including for older callers.
        let age = verification.map { Date.now.timeIntervalSince($0.checkedAt) }
        let verified = verification?.satisfied == true && !(verification?.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (age.map { $0 >= 0 && $0 <= 30 } ?? false)
        record.status = status == .completed && !verified ? .needsReview : status
        record.verification = verification
        record.report = String(report.prefix(4000)); record.updatedAt = .now
        try write(record)
    }
    public func read(_ id: String) throws -> AgentTaskCheckpoint {
        let file = try path(id)
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? .max) <= 65536 else {
            throw SoftFailure("Task checkpoint is not a regular bounded file.")
        }
        let record = try JSONDecoder().decode(AgentTaskCheckpoint.self, from: Data(contentsOf: file))
        guard record.id == id else { throw SoftFailure("Task checkpoint identity mismatch.") }
        return record
    }
    private func path(_ id: String) throws -> URL {
        guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { throw SoftFailure("Use an exact task checkpoint ID from the task list.") }
        return directory.appendingPathComponent(id + ".json")
    }
    private func write(_ record: AgentTaskCheckpoint) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: try path(record.id), options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: try path(record.id).path)
    }
}
