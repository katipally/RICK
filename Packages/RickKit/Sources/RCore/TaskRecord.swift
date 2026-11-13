import Foundation

public struct AgentTaskVerification: Codable, Sendable, Equatable {
    public let satisfied: Bool
    public let evidence: String
    public let checkedAt: Date

    public init(satisfied: Bool, evidence: String, checkedAt: Date) { self.satisfied = satisfied; self.evidence = evidence; self.checkedAt = checkedAt }
}

public struct TaskRecord: Codable, Sendable, Identifiable, Equatable {
    /// Origin of the task each main-chat turn creates. Task lists for workers leave these out.
    public static let chatOrigin = "chat"
    /// Origin of a task the chat handed off with `task start`. It runs beside the chat and reports back to it.
    public static let backgroundOrigin = "notch-task"
    /// Origin of a crew: the root task of helpers the chat launched together for one goal. It runs no turn; its report is the helpers' reports combined.
    public static let crewOrigin = "crew"
    public let id: TaskID
    public let origin: String
    /// Set on a sub-agent's task. `rootID` is the chat or task at the top of the tree, so cancelling or auditing a tree is one lookup.
    public let parentID: TaskID?
    public let rootID: TaskID?
    /// The conversation whose messages this task's turn is part of, for a task a person started from the command line or the Notch. Nil for the rest.
    public let conversation: String?
    /// The `WorkerRole` id of a crew helper. Nil for every other task.
    public let role: String?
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
                outwardAt: Date? = nil, verification: AgentTaskVerification? = nil, lastSeq: UInt64 = 0, createdAt: Date = .now, updatedAt: Date = .now, parentID: TaskID? = nil, rootID: TaskID? = nil, conversation: String? = nil, role: String? = nil) {
        self.id = id; self.origin = origin; self.parentID = parentID; self.rootID = rootID; self.conversation = conversation; self.role = role; self.goal = goal; self.status = status; self.outcome = outcome; self.progress = progress; self.report = report
        self.attempts = attempts; self.restarts = restarts; self.pendingTool = pendingTool; self.outwardAt = outwardAt; self.verification = verification
        self.lastSeq = lastSeq; self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    /// A task still `running` at launch lost its process. With no outward action it reruns once; after one, or any outward action, it is failed and never repeated.
    public mutating func recoverAfterCrash(now: Date = .now) -> [RickEvent] {
        guard status.isWorking else { return [] }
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
