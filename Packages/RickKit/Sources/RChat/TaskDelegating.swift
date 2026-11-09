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

    public init(id: TaskID, title: String, status: TaskStatus, outcome: TaskOutcome? = nil, progress: String = "", report: String = "", question: String? = nil, updatedAt: Date = .now) {
        self.id = id; self.title = title; self.status = status; self.outcome = outcome; self.progress = progress; self.report = report; self.question = question; self.updatedAt = updatedAt
    }

    /// The question is the part of `progress` after this marker, which the engine writes when the task stops to ask.
    public static let askedMarker = "Asked: "

    public init(_ record: TaskRecord) {
        let asked = record.status == .needsInput && record.progress.hasPrefix(Self.askedMarker)
        self.init(id: record.id, title: Self.title(of: record.goal), status: record.status, outcome: record.outcome, progress: record.progress, report: record.report,
                  question: asked ? String(record.progress.dropFirst(Self.askedMarker.count)) : nil, updatedAt: record.updatedAt)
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

/// Where a delegated task runs. `auto` lets Rick pick: quick work that needs the person's own logins stays on this Mac, long, risky or parallel work goes to a throwaway VM.
@Generable public enum TaskTarget: String, Codable, Sendable { case auto, mac, sandbox }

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
    /// The same, run where `target` says. A delegate that has no sandbox runs it on this Mac.
    func start(brief: String, userWords: String, history: [NeutralMessage], target: TaskTarget, from: TaskID?) async throws -> BackgroundSummary
    /// The same, done by `agent`. Claude Code and Codex need `directory`, the absolute folder they work in, and run on this Mac.
    func start(brief: String, userWords: String, history: [NeutralMessage], target: TaskTarget, agent: TaskAgent, directory: String?, from: TaskID?) async throws -> BackgroundSummary
    /// Background tasks that are not finished, newest first.
    func list() async -> [BackgroundSummary]
    func summary(_ id: TaskID) async -> BackgroundSummary?
    func steer(_ id: TaskID, _ text: String) async throws
    func stop(_ id: TaskID) async throws
    /// Runs a task that ended, was interrupted or never finished again, starting from a fresh look at where it left off.
    func resume(_ id: TaskID) async throws
}

extension TaskDelegating {
    public func resume(_ id: TaskID) async throws { throw SoftFailure("This build cannot resume a task from here.") }
    public func start(brief: String, userWords: String, history: [NeutralMessage], target: TaskTarget, from: TaskID?) async throws -> BackgroundSummary {
        try await start(brief: brief, userWords: userWords, history: history, from: from)
    }
    public func start(brief: String, userWords: String, history: [NeutralMessage], target: TaskTarget, agent: TaskAgent, directory: String?, from: TaskID?) async throws -> BackgroundSummary {
        guard agent == .rick else { throw SoftFailure("This build cannot hand a task to \(agent.title).") }
        return try await start(brief: brief, userWords: userWords, history: history, target: target, from: from)
    }
}
