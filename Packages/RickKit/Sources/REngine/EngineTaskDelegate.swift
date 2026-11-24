import Foundation
import RAgents
import RChat
import RStore

/// The chat's way to hand work to the engine and follow it, and to read what a routine run left. The tools in RTools see only `TaskDelegating`.
public final class EngineTaskDelegate: TaskDelegating {
    private let engine: Engine
    private let store: TaskStore
    private let waits: WaitStore?

    public init(engine: Engine, store: TaskStore, waits: WaitStore? = nil) { self.engine = engine; self.store = store; self.waits = waits }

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
        ((try? await store.inbox(limit: 50)) ?? []).filter { TurnSource(origin: $0.origin).reportsBack || $0.inLedger }.map(BackgroundSummary.init)
    }

    public func summary(_ id: TaskID) async -> BackgroundSummary? { try? await lookup(id) }

    /// An exact id, else the one task whose id starts with `id`. An ambiguous prefix is refused with its matches. A task is visible when it reports back or is on the in-flight list.
    public func lookup(_ id: String) async throws -> BackgroundSummary {
        let prefix = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { throw SoftFailure("Give a task id.") }
        let found = try await store.tasks(withPrefix: prefix).filter { TurnSource(origin: $0.origin).reportsBack || $0.inLedger }
        if let exact = found.first(where: { $0.id == prefix }) { return BackgroundSummary(exact) }
        guard let only = found.first else { throw SoftFailure("No background task \(id).") }
        guard found.count == 1 else { throw SoftFailure("\(id) matches several tasks. Use more of the id:\n" + found.map { "\($0.id.prefix(12)) \(BackgroundSummary($0).title)" }.joined(separator: "\n")) }
        return BackgroundSummary(only)
    }

    public func track(from task: TaskID, title: String?, doneWhen: String, waitingOn: String?, key: String?, now: String?) async throws -> BackgroundSummary {
        let named = key.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(TaskRecord.Ledger.key)) }.flatMap { $0.isEmpty ? nil : $0 }
        do {
            guard let tracked = try await store.track(task, title: title, doneWhen: doneWhen, waitingOn: waitingOn, key: named, now: now) else { throw SoftFailure("This turn has no task to track.") }
            return BackgroundSummary(tracked.task)
        } catch let error as TaskStoreError { throw SoftFailure(error.message) }
    }

    public func update(_ id: String, title: String?, doneWhen: String?, now: String?, waitingOn: String?) async throws -> BackgroundSummary {
        let found = try await lookup(id)
        guard found.isActive else { throw SoftFailure("Task \(found.id.prefix(8)) already ended.") }
        let saved = try await store.update(found.id) { record in
            record.apply(title: title, doneWhen: doneWhen, waitingOn: waitingOn, now: now); record.updatedAt = .now
            return []
        }
        guard let saved else { throw SoftFailure("No background task \(id).") }
        return BackgroundSummary(saved)
    }

    public func finish(_ id: String, done: Bool, result: String, evidence: String) async throws -> BackgroundSummary {
        let found = try await lookup(id)
        let proof = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !done || !proof.isEmpty else { throw SoftFailure("Done needs evidence: what you saw that shows it is true. Without it, cancel the item or keep it open.") }
        let report = String(result.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000)), checked = String(proof.prefix(2000))
        let saved = try await store.update(found.id) { record in
            guard !record.status.isWorking else { throw SoftFailure("Task \(record.id.prefix(8)) is still running. Stop it first.") }
            guard BackgroundSummary(record).isActive else { throw SoftFailure("Task \(record.id.prefix(8)) already ended.") }
            record.status = done ? .completed : .cancelled; record.outcome = done ? .completed : .cancelled
            record.pendingTool = nil; record.updatedAt = .now
            if !report.isEmpty { record.report = report }
            if done { record.verification = AgentTaskVerification(satisfied: true, evidence: checked, checkedAt: .now) }
            var events: [RickEvent] = record.report.isEmpty ? [] : [.textSnapshot(text: record.report)]
            events.append(.taskStatus(status: record.status, reason: record.outcome?.rawValue))
            return events
        }
        guard let saved else { throw SoftFailure("No background task \(id).") }
        _ = try? await waits?.cancelAll(of: saved.id, reason: "The task was finished.")
        return BackgroundSummary(saved)
    }

    public func steer(_ id: TaskID, _ text: String) async throws { try await engine.steer(id, fromModel: text) }
    public func stop(_ id: TaskID) async throws { _ = try await engine.perform(.stop(task: id)) }
    public func resume(_ id: TaskID) async throws { _ = try await engine.perform(.resume(task: id, surface: "notch")) }
}
