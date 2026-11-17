import Foundation
import RAgents
import RChat
import RStore

/// The chat's way to hand work to the engine and follow it, and to read what a routine run left. The tools in RTools see only `TaskDelegating`.
public final class EngineTaskDelegate: TaskDelegating {
    private let engine: Engine
    private let store: any TaskStoring

    public init(engine: Engine, store: any TaskStoring) { self.engine = engine; self.store = store }

    public var running: Set<TaskID> { engine.liveBackground.withLock { $0 } }

    public func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary {
        try await start(brief: brief, userWords: userWords, history: history, agent: .rick, directory: nil, from: from)
    }

    public func start(routine: String, brief: String, from: TaskID?) async throws -> BackgroundSummary {
        BackgroundSummary(try await engine.startBackground(BackgroundJob(brief: brief, userWords: "", startedBy: from, routineID: routine)))
    }

    public func start(brief: String, userWords: String, history: [NeutralMessage], agent: TaskAgent, directory: String?, from: TaskID?) async throws -> BackgroundSummary {
        BackgroundSummary(try await engine.startBackground(BackgroundJob(brief: brief, userWords: userWords, history: history, startedBy: from, agent: AgentKind(rawValue: agent.rawValue), directory: directory, trusted: TrustSeed.current)))
    }

    public func start(brief: String, userWords: String, history: [NeutralMessage], agentName: String?, longJob: Bool, minutes: Int?, from: TaskID?) async throws -> BackgroundSummary {
        BackgroundSummary(try await engine.startBackground(BackgroundJob(brief: brief, userWords: userWords, history: history, startedBy: from, agentName: agentName, longJob: longJob, minutes: minutes, trusted: TrustSeed.current)))
    }

    public func startCrew(goal: String, members: [CrewMember], userWords: String, from: TaskID?) async throws -> BackgroundSummary {
        BackgroundSummary(try await engine.startCrew(goal: goal, members: members, userWords: userWords, startedBy: from))
    }

    public func list() async -> [BackgroundSummary] {
        ((try? await store.recent(limit: 50, excluding: TaskRecord.chatOrigin)) ?? []).filter { TurnSource(origin: $0.origin).reportsBack }.map(BackgroundSummary.init)
    }

    public func summary(_ id: TaskID) async -> BackgroundSummary? {
        guard let record = try? await store.task(id), TurnSource(origin: record.origin).reportsBack else { return nil }
        return BackgroundSummary(record)
    }

    public func steer(_ id: TaskID, _ text: String) async throws { try await engine.steer(id, fromModel: text) }
    public func stop(_ id: TaskID) async throws { _ = try await engine.perform(.stop(task: id)) }
    public func resume(_ id: TaskID) async throws { _ = try await engine.perform(.resume(task: id, surface: "notch")) }
}
