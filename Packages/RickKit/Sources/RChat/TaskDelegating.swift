import Foundation
import FoundationModels

/// What the chat and its tools know of a background task.
public struct BackgroundSummary: Sendable, Equatable, Identifiable {
    public let id: TaskID
    public let title: String
    public let status: TaskStatus
    public let outcome: TaskOutcome?
    public let progress: String
    public let report: String
    /// What the task asked and still waits on, while its status is `needsInput`.
    public let question: String?
    public let updatedAt: Date
    /// The chat that handed the task off, nil for a task nobody's chat started.
    public let conversation: String?
    /// Who or what the task waits on, and the test that closes it. Both are nil unless the chat set them.
    public let waitingOn: String?
    public let doneWhen: String?

    public init(id: TaskID, title: String, status: TaskStatus, outcome: TaskOutcome? = nil, progress: String = "", report: String = "", question: String? = nil, updatedAt: Date = .now, conversation: String? = nil, waitingOn: String? = nil, doneWhen: String? = nil) {
        self.waitingOn = waitingOn; self.doneWhen = doneWhen; self.conversation = conversation; self.id = id; self.title = title; self.status = status; self.outcome = outcome; self.progress = progress; self.report = report; self.question = question; self.updatedAt = updatedAt
    }

    /// The question is the part of `progress` after this marker, which the engine writes when the task stops to ask.
    public static let askedMarker = "Asked: "

    public init(_ record: TaskRecord) {
        let asked = record.status == .needsInput && record.progress.hasPrefix(Self.askedMarker)
        self.init(id: record.id, title: record.title ?? Self.title(of: record.goal), status: record.status, outcome: record.outcome, progress: record.progress, report: record.report,
                  question: asked ? String(record.progress.dropFirst(Self.askedMarker.count)) : nil, updatedAt: record.updatedAt, conversation: record.conversation, waitingOn: record.waitingOn, doneWhen: record.doneWhen)
    }

    /// The brief's first sentence, at most 80 characters.
    public static func title(of goal: String) -> String {
        let line = goal.split(whereSeparator: \.isNewline).first.map(String.init) ?? goal
        let end = [". ", "! ", "? "].compactMap { line.range(of: $0)?.lowerBound }.min() ?? line.endIndex
        let sentence = line[..<end].trimmingCharacters(in: .whitespaces)
        return String((sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence).prefix(80))
    }

    /// Still doing something, or waiting on the person.
    public var isActive: Bool { status != .completed && status != .failed && status != .cancelled }
}

/// Who does a delegated task: Rick's own model, or an installed coding agent that works in a folder on this Mac.
@Generable public enum TaskAgent: String, Codable, Sendable {
    case rick, claude, codex

    public var title: String { switch self { case .rick: "Rick"; case .claude: "Claude Code"; case .codex: "Codex" } }
}

/// How the chat hands work to the engine. RTools cannot see the engine, so the app supplies this seam.
public protocol TaskDelegating: Sendable {
    /// Background tasks with a live run. A Stop in the chat must leave their approvals alone.
    var running: Set<TaskID> { get }
    /// Returns as soon as the task is running. `from` is the chat turn that handed it off.
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary
    /// The same, done by `agent`. Claude Code and Codex need `directory`, the absolute folder they work in, and run on this Mac.
    func start(brief: String, userWords: String, history: [NeutralMessage], agent: TaskAgent, directory: String?, from: TaskID?) async throws -> BackgroundSummary
    /// The same as a named agent (`agentName`, a name or id) and/or a long job of up to `minutes`, nil for the setting. Rick's own model does it.
    func start(brief: String, userWords: String, history: [NeutralMessage], agentName: String?, longJob: Bool, minutes: Int?, from: TaskID?) async throws -> BackgroundSummary
    /// Runs routine `routine`'s prompt as a task the person is here for, so what the routine is allowed while away applies and a card can add to it.
    func start(routine: String, brief: String, from: TaskID?) async throws -> BackgroundSummary
    /// Starts one helper per member, in parallel, for one `goal`. The summary is the crew's: its report is the helpers' reports combined, when they all end.
    func startCrew(goal: String, members: [CrewMember], userWords: String, from: TaskID?) async throws -> BackgroundSummary
    /// Background tasks that are not finished, newest first.
    func list() async -> [BackgroundSummary]
    func summary(_ id: TaskID) async -> BackgroundSummary?
    /// The task `id` names, in full or as the first characters of its id. Throws when none matches or several do.
    func lookup(_ id: String) async throws -> BackgroundSummary
    /// Puts the task of the calling turn, `from`, on the in-flight list, or updates the open item that has the same `key`. `now` is what is going on.
    func track(from: TaskID, title: String?, doneWhen: String, waitingOn: String?, key: String?, now: String?) async throws -> BackgroundSummary
    /// Changes what the in-flight list shows of task `id`. A field left nil stays as it was.
    func update(_ id: String, title: String?, doneWhen: String?, now: String?, waitingOn: String?) async throws -> BackgroundSummary
    /// Closes task `id`: done, with the `evidence` that shows it, or cancelled. Its waits and follow-ups end with it.
    func finish(_ id: String, done: Bool, result: String, evidence: String) async throws -> BackgroundSummary
    func steer(_ id: TaskID, _ text: String) async throws
    func stop(_ id: TaskID) async throws
    /// Runs a task that ended, was interrupted or never finished again, starting from a fresh look at where it left off.
    func resume(_ id: TaskID) async throws
}

extension TaskDelegating {
    public func lookup(_ id: String) async throws -> BackgroundSummary {
        guard let found = await summary(id) else { throw SoftFailure("No background task \(id).") }
        return found
    }
    public func track(from: TaskID, title: String?, doneWhen: String, waitingOn: String?, key: String?, now: String?) async throws -> BackgroundSummary { throw SoftFailure("This build cannot track tasks.") }
    public func update(_ id: String, title: String?, doneWhen: String?, now: String?, waitingOn: String?) async throws -> BackgroundSummary { throw SoftFailure("This build cannot update tasks.") }
    public func finish(_ id: String, done: Bool, result: String, evidence: String) async throws -> BackgroundSummary { throw SoftFailure("This build cannot finish tasks.") }
    public func start(routine: String, brief: String, from: TaskID?) async throws -> BackgroundSummary { try await start(brief: brief, userWords: "", history: [], from: from) }
    public func resume(_ id: TaskID) async throws { throw SoftFailure("This build cannot resume a task from here.") }
    public func startCrew(goal: String, members: [CrewMember], userWords: String, from: TaskID?) async throws -> BackgroundSummary { throw SoftFailure("This build cannot start a crew.") }
    public func start(brief: String, userWords: String, history: [NeutralMessage], agentName: String?, longJob: Bool, minutes: Int?, from: TaskID?) async throws -> BackgroundSummary {
        throw SoftFailure("This build cannot start a named agent or a long job.")
    }
    public func start(brief: String, userWords: String, history: [NeutralMessage], agent: TaskAgent, directory: String?, from: TaskID?) async throws -> BackgroundSummary {
        guard agent == .rick else { throw SoftFailure("This build cannot hand a task to \(agent.title).") }
        return try await start(brief: brief, userWords: userWords, history: history, from: from)
    }
}
