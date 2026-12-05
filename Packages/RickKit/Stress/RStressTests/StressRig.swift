import Foundation
import FoundationModels
import os
import RChat
import RHome
import RMCP
import RStore
import RTools
@testable import REngine

struct StressModel: ChatModel {
    let hold: Duration
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                try? await Task.sleep(for: hold)
                continuation.yield(.textSnapshot("done")); continuation.yield(.stop(.endTurn)); continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }
}

struct NeverAsks: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .allowOnce }
}

/// A controllable clock for the scheduler.
final class StressClock: Sendable {
    private let state: OSAllocatedUnfairLock<(now: Date, zone: TimeZone)>
    init(_ start: Date = .now, zone: TimeZone = TimeZone(identifier: "UTC")!) { state = OSAllocatedUnfairLock(initialState: (start, zone)) }
    var now: Date { get { state.withLock { $0.now } } set { state.withLock { $0.now = newValue } } }
    var zone: TimeZone { get { state.withLock { $0.zone } } set { state.withLock { $0.zone = newValue } } }
    func advance(_ seconds: TimeInterval) { state.withLock { $0.now = $0.now.addingTimeInterval(seconds) } }
}

/// A file-backed database under a scratch home, the stores around it and an engine with a model that answers after `hold`.
@MainActor final class StressRig {
    let home: RickHome
    let database: RickDatabase
    let store: TaskStore
    let agenda: AgendaStore
    let waits: WaitStore
    let engine: Engine
    let clock: StressClock
    let started = OSAllocatedUnfairLock(initialState: 0)

    init(_ name: String, hold: Duration = .milliseconds(5), clock: StressClock = StressClock(), room: @escaping @Sendable () async -> Bool = { true }) async throws {
        home = try Stress.home(name)
        try home.prepare()
        database = try await RickDatabase.open(directory: home.data)
        store = TaskStore(database: database)
        agenda = AgendaStore(writer: database.writer)
        waits = WaitStore(database: database)
        self.clock = clock
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        let approver = Approver(settings: settings, presenter: NeverAsks(), audit: nil, tasks: store, sessionPass: .declined)
        let started = started
        var host = EngineHost(store: store, approver: approver, audit: AuditStore(database: database), skills: SkillLibrary(directory: home.skills)) { job in
            started.withLock { $0 += 1 }
            return PreparedTurn(model: StressModel(hold: hold), request: ModelRequest(messages: job.history + [.user(job.prompt)]))
        }
        host.agenda = agenda
        host.waits = waits
        host.now = { [clock] in clock.now }
        host.systemZone = { [clock] in clock.zone }
        engine = Engine(host: host)
        _ = await engine.makeScheduler()
    }

    /// Reminders the scheduler has surfaced, read from the rows it marked.
    func surfaced() async throws -> Int {
        try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM agenda WHERE kind = 'reminder' AND (notified_at IS NOT NULL OR status = 'done')")! }
    }

    /// Watch runs the scheduler holds open right now.
    func runningRuns() async throws -> Int {
        try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM agenda_runs WHERE state IN ('claimed', 'running')")! }
    }

    func cleanUp() async {
        await engine.shutdown()
        try? await database.close()
        try? FileManager.default.removeItem(at: home.root)
    }
}

func reminder(_ title: String, at date: Date) -> AgendaDraft {
    AgendaDraft(kind: .reminder, title: title, note: "why: " + title, cadence: .once(date), zone: "UTC")
}

func watch(_ name: String, every seconds: Int = 3600, zone: String? = "UTC") -> AgendaDraft {
    AgendaDraft(kind: .watch, title: name, note: "do " + name, cadence: .every(seconds: seconds), zone: zone)
}
