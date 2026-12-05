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

/// What a turn's model rounds used, as the provider counted it. `input` is the part billed at the full price, `cacheRead` and `cacheWrite` the cached part, so a turn whose prefix held shows
/// a small `input` and a large `cacheRead`. Providers that bill no write (OpenAI, Gemini) report `cacheWrite` 0.
public struct TurnUsage: Codable, Sendable, Equatable {
    public var input = 0, cacheWrite = 0, cacheRead = 0, output = 0
    public init(input: Int = 0, cacheWrite: Int = 0, cacheRead: Int = 0, output: Int = 0) { self.input = input; self.cacheWrite = cacheWrite; self.cacheRead = cacheRead; self.output = output }
    public static func += (total: inout TurnUsage, other: TurnUsage) {
        total.input += other.input; total.cacheWrite += other.cacheWrite; total.cacheRead += other.cacheRead; total.output += other.output
    }
    /// Every token the requests were billed for, cached ones included, as the token limits count them.
    public var total: Int { input + cacheWrite + cacheRead + output }
}

/// The part of a turn's budget that ended it.
public enum TurnLimit: String, Codable, Sendable {
    case rounds, toolCalls, outputTokens, wallClock, repeated
    /// The input and output tokens one turn may use, or the day's across every turn, as Settings > Usage sets them.
    case tokens, dailyTokens
    /// This month's spending reached the monthly limit in Settings > Usage.
    case monthlySpend
    /// A token or spending limit, which a person lifts with Continue; the others end the turn's own work.
    public var isTokens: Bool { self == .tokens || self == .dailyTokens || self == .monthlySpend }
}

/// How a turn ended in the model's own words, checked against its tools. `could_not` and `needs_user` carry the reason or question as `detail`.
public enum OutcomeKind: String, Codable, Sendable {
    case done, couldNot = "could_not", needsUser = "needs_user", unknown, empty, truncated
}

/// How a model-called tool ended, decided where the call ran so a client need not read it from the result text.
public enum ToolCallStatus: String, Codable, Sendable {
    case ok, failed
    /// The user or the trust ledger said no.
    case refused
    /// Per-app control or another consent was off, so nothing ran.
    case blocked

    /// A status a newer build wrote reads as failed, so a downgrade still loads the event.
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
    }
}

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
    /// What the model sent to one of its tool calls and what came back, each redacted and cut to a few KB, so a turn can be replayed. `id` is the id of the tool step the call made, so the step can keep the call, or the model's call id when the call made no step. `status` is how the call ended; an event saved without one is read from `result`.
    case toolDetail(id: String, name: String, arguments: String, result: String, status: ToolCallStatus? = nil)
    /// The model stopped at its token limit, so the reply ends mid-thought.
    case cutOff
    /// How many model rounds the turn took, and which limit ended it, if one did. A turn that stopped at a limit ends `failed` with the outcome `limitReached`.
    case turnStats(rounds: Int, limit: TurnLimit?, usage: TurnUsage? = nil)
    /// Sent once before the turn ends. Only `done` claims success; `unknown` means tools ran and the reply never said how it ended.
    case outcome(kind: OutcomeKind, detail: String? = nil)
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
    /// The model failure behind a `failed` that ends the turn, as `FailureKind` and `FailureAction` raw values, so a client can act on it without reading the message.
    case modelFailure(kind: String, message: String, actions: [String])
    /// A background task stopped to ask the person something. Answering with a steer resumes it.
    case question(id: String, text: String, options: [String])
    /// A tag the model wrote in its reply, taken out of the text. It follows the snapshot that holds the sentence it belongs to.
    case cue(cue: ReplyCue)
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
    func recent(limit: Int, excluding origin: String?) async throws -> [TaskRecord]
    /// The tasks the Tasks inbox lists, not from a chat unless on the in-flight list or waiting on the person: every open one, and the `limit` newest finished.
    func inbox(limit: Int) async throws -> [TaskRecord]
    /// Applies the restart policy to every task left `running` by a dead process.
    func recoverInterrupted() async throws
}

extension TaskStoring {
    public func inbox(limit: Int) async throws -> [TaskRecord] { try await recent(limit: limit, excluding: TaskRecord.chatOrigin) }
}
