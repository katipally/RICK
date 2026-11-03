import Foundation
import RChat
import RStore

/// The chat's way to hand work to the engine and follow it, and to read what a routine run left. The tools in RTools see only `TaskDelegating`.
public final class EngineTaskDelegate: TaskDelegating {
    private let engine: Engine
    private let store: any TaskStoring

    public init(engine: Engine, store: any TaskStoring) { self.engine = engine; self.store = store }

    public var running: Set<TaskID> { engine.liveBackground.withLock { $0 } }

    public func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary {
        BackgroundSummary(try await engine.startBackground(BackgroundJob(brief: brief, userWords: userWords, history: history, startedBy: from)))
    }

    public func list() async -> [BackgroundSummary] {
        ((try? await store.recent(limit: 50, excluding: TaskRecord.chatOrigin)) ?? []).filter { TurnSource(origin: $0.origin).reportsBack }.map(BackgroundSummary.init)
    }

    public func summary(_ id: TaskID) async -> BackgroundSummary? {
        guard let record = try? await store.task(id), TurnSource(origin: record.origin).reportsBack else { return nil }
        return BackgroundSummary(record)
    }

    public func steer(_ id: TaskID, _ text: String) async throws { _ = try await engine.perform(.steer(task: id, text: text)) }
    public func stop(_ id: TaskID) async throws { _ = try await engine.perform(.stop(task: id)) }
}
