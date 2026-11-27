import Foundation

public struct AgentTaskVerification: Codable, Sendable, Equatable {
    public let satisfied: Bool
    public let evidence: String
    public let checkedAt: Date

    public init(satisfied: Bool, evidence: String, checkedAt: Date) { self.satisfied = satisfied; self.evidence = evidence; self.checkedAt = checkedAt }
}

public struct TaskRecord: Codable, Sendable, Identifiable, Equatable {
    public enum Ledger { public static let title = 80, doneWhen = 200, waitingOn = 120, key = 200 }
    /// Origin of the task each main-chat turn creates. Task lists for workers leave these out.
    public static let chatOrigin = "chat"
    /// Origin of a main-chat turn that a Telegram message started. It is a chat turn in every way, except that Activity lists it, labeled with where it came from.
    public static let telegramOrigin = "telegram"
    /// Origin of a task the chat handed off with `task start`. It runs beside the chat and reports back to it.
    public static let backgroundOrigin = "notch-task"
    /// Origin of a crew: the root task of helpers the chat launched together for one goal. It runs no turn; its report is the helpers' reports combined.
    public static let crewOrigin = "crew"
    /// The progress of a task that has done nothing yet.
    public static let freshProgress = "No action dispatched yet."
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
    /// What Rick's in-flight list shows for this task, set by `task track` or `task start`. Each is clipped to its `Ledger` limit.
    public var title: String?
    /// The test that closes the task: what must be true before Rick calls it done.
    public var doneWhen: String?
    /// Who or what Rick waits on while the task is `waiting`.
    public var waitingOn: String?
    /// A name for the piece of work, so tracking it again updates this task and does not add one. Unique among open ledger items.
    public var key: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(id: TaskID = UUID().uuidString, origin: String = "subagent", goal: String, status: TaskStatus = .running, outcome: TaskOutcome? = nil,
                progress: String = TaskRecord.freshProgress, report: String = "", attempts: Int = 1, restarts: Int = 0, pendingTool: String? = nil,
                outwardAt: Date? = nil, verification: AgentTaskVerification? = nil, lastSeq: UInt64 = 0, createdAt: Date = .now, updatedAt: Date = .now, parentID: TaskID? = nil, rootID: TaskID? = nil, conversation: String? = nil, role: String? = nil,
                title: String? = nil, doneWhen: String? = nil, waitingOn: String? = nil, key: String? = nil) {
        self.id = id; self.origin = origin; self.parentID = parentID; self.rootID = rootID; self.conversation = conversation; self.role = role; self.goal = goal; self.status = status; self.outcome = outcome; self.progress = progress; self.report = report
        self.attempts = attempts; self.restarts = restarts; self.pendingTool = pendingTool; self.outwardAt = outwardAt; self.verification = verification
        self.lastSeq = lastSeq; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.title = title; self.doneWhen = doneWhen; self.waitingOn = waitingOn; self.key = key
    }

    /// Whether the task is on Rick's in-flight list. Mirrors the membership test `TaskStore` runs in SQL.
    public var inLedger: Bool { parentID == nil && role == nil && (origin == Self.backgroundOrigin || origin == Self.crewOrigin || doneWhen != nil || status == .waiting) }

    /// Sets the ledger fields a caller gave, each clipped to its limit; one left nil or blank stays as it was. `now` is what the task is doing, which is its `progress`.
    public mutating func apply(title: String? = nil, doneWhen: String? = nil, waitingOn: String? = nil, now: String? = nil) {
        func clipped(_ text: String?, _ limit: Int) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return String(text.prefix(limit))
        }
        self.title = clipped(title, Ledger.title) ?? self.title
        self.doneWhen = clipped(doneWhen, Ledger.doneWhen) ?? self.doneWhen
        self.waitingOn = clipped(waitingOn, Ledger.waitingOn) ?? self.waitingOn
        progress = clipped(now, 1000) ?? progress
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
