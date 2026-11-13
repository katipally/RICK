import Foundation

public typealias TaskID = String

public enum TaskStatus: String, Codable, Sendable, CaseIterable {
    case queued, running, waiting, needsApproval, needsInput, paused, completed, failed, cancelled

    /// A turn is in flight: running, or running and held at an approval.
    public var isWorking: Bool { self == .running || self == .needsApproval }
}

/// Why a task stopped or paused. `status` is the coarse state every surface shows; this is the reason inside it.
public enum TaskOutcome: String, Codable, Sendable {
    case completed, needsReview, cancelled, failed, interrupted
    /// The model could not be reached or is not ready, as opposed to a task that ran and failed.
    case modelUnavailable
    /// The turn used up its budget before it finished. What it did is kept, and a new message can continue it.
    case limitReached
    public var status: TaskStatus {
        switch self {
        case .completed: .completed
        case .needsReview: .needsInput
        case .cancelled: .cancelled
        case .failed, .interrupted, .modelUnavailable, .limitReached: .failed
        }
    }
}

/// The part of a turn's budget that ended it.
public enum TurnLimit: String, Codable, Sendable { case rounds, toolCalls, outputTokens, wallClock, repeated }

/// Labeled payloads keep the JSON readable and stable for the CLI. A case this build cannot decode is skipped on replay.
public enum RickEvent: Codable, Sendable, Equatable {
    case taskCreated(goal: String, origin: String)
    case taskStatus(status: TaskStatus, reason: String?)
    case turnStarted(attempt: Int)
    case turnEnded(status: TaskStatus, outcome: TaskOutcome?)
    case textDelta(text: String)
    case textSnapshot(text: String)
    case thinkingDelta(text: String)
    case thinkingSnapshot(text: String)
    /// `id`, `argument`, `status`, `result` and `ms` let a replay rebuild a tool step. `risk` is unknown until the gate classifies the call.
    case toolStarted(name: String, risk: Risk? = nil, id: String? = nil, argument: String? = nil)
    case toolFinished(name: String, id: String? = nil, status: ToolStep.Status? = nil, result: String? = nil, ms: Int? = nil)
    /// What the model sent to one of its tool calls and what came back, each redacted and cut to a few KB, so a turn can be replayed. `id` is the id of the tool step the call made, so the step can keep the call, or the model's call id when the call made no step.
    case toolDetail(id: String, name: String, arguments: String, result: String)
    /// The model stopped at its token limit, so the reply ends mid-thought.
    case cutOff
    /// How many model rounds the turn took, and which limit ended it, if one did. A turn that stopped at a limit ends `failed` with the outcome `limitReached`.
    case turnStats(rounds: Int, limit: TurnLimit?)
    case checkpoint(progress: String)
    case approvalRequested(id: String, tool: String, action: String, summary: String, risk: Risk, expiresAt: Date)
    case approvalResolved(id: String, decision: ApprovalDecision, by: Surface)
    case notice(text: String)
    /// Which model wrote the reply, as a message row records it. A fallback sends it again with the new one.
    case answered(model: String, provider: String)
    /// A card for the chat. The tree was checked against the limits when it decoded; `fallback` is the text that stands in for it.
    case widget(id: String, tree: WidgetTree, fallback: String)
    case widgetUpdate(id: String, patch: WidgetPatch, fallback: String)
    /// A picture a tool made, already saved in the attachment store. `source.name` describes it.
    case image(source: ImageSource)
    case steered(text: String)
    /// A sub-agent began, on its own task. Its tool steps appear in the parent's stream like any other.
    case childStarted(id: TaskID, goal: String)
    case childEnded(id: TaskID, outcome: TaskOutcome, summary: String)
    case retrying(attempt: Int, delaySeconds: Int, reason: String)
    case failed(message: String)
    /// A background task stopped to ask the person something. Answering with a steer resumes it.
    case question(id: String, text: String, options: [String])
}

public struct EventEnvelope: Codable, Sendable, Equatable {
    public static let version = 1
    public let v: Int
    /// Monotonic per engine, starting at 1. Unique across tasks, so it is the resume cursor for one task or for all of them.
    public let seq: UInt64
    public let taskID: TaskID
    public let turnID: String?
    public let at: Date
    public let event: RickEvent

    public init(v: Int = Self.version, seq: UInt64, taskID: TaskID, turnID: String?, at: Date = .now, event: RickEvent) {
        self.v = v; self.seq = seq; self.taskID = taskID; self.turnID = turnID; self.at = at; self.event = event
    }

    /// The wire form every surface shares: one JSON object per envelope.
    public static var encoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = .sortedKeys; return e }
    public static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

/// Replay from storage. `truncated` means events between `since` and the oldest retained one were pruned, so the client should reload the task snapshot.
public struct EventPage: Sendable {
    public let events: [EventEnvelope]
    public let truncated: Bool
    public init(events: [EventEnvelope], truncated: Bool) { self.events = events; self.truncated = truncated }
}

/// The storage a journal needs. It lives in RChat because RStore depends on RChat, not the other way around.
public protocol TaskStoring: Sendable {
    func create(_ record: TaskRecord, events: [RickEvent]) async throws -> TaskRecord
    /// Applies `change` and appends its events in one transaction. Returns nil when the task does not exist.
    func update(_ id: TaskID, _ change: @Sendable (inout TaskRecord) throws -> [RickEvent]) async throws -> TaskRecord?
    func task(_ id: TaskID) async throws -> TaskRecord?
    /// True when the task is stored or was pruned by retention, so an old file for it must not be imported again.
    func knows(_ id: TaskID) async throws -> Bool
    func recent(limit: Int, excluding origin: String?) async throws -> [TaskRecord]
    /// Applies the restart policy to every task left `running` by a dead process.
    func recoverInterrupted() async throws
    /// Inserts records whose IDs are new. Returns how many were inserted.
    func importRecords(_ records: [TaskRecord]) async throws -> Int
}
