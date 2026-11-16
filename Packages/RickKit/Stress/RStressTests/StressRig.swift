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
    let routines: RoutineStore
    let waits: WaitStore
    let engine: Engine
    let clock: StressClock
    let started = OSAllocatedUnfairLock(initialState: 0)
    let fired = OSAllocatedUnfairLock(initialState: [Routine]())

    init(_ name: String, hold: Duration = .milliseconds(5), clock: StressClock = StressClock(), room: @escaping @Sendable () async -> Bool = { true }) async throws {
        home = try Stress.home(name)
        try home.prepare()
        database = try await RickDatabase.open(directory: home.data)
        store = TaskStore(database: database)
        routines = RoutineStore(database: database)
        waits = WaitStore(database: database)
        self.clock = clock
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        let approver = Approver(settings: settings, presenter: NeverAsks(), audit: nil, tasks: store, sessionPass: .declined)
        let started = started, fired = fired
        var host = EngineHost(store: store, approver: approver, audit: AuditStore(database: database), skills: SkillLibrary(directory: home.skills)) { job in
            started.withLock { $0 += 1 }
            return PreparedTurn(model: StressModel(hold: hold), request: ModelRequest(messages: job.history + [.user(job.prompt)]))
        }
        host.routines = routines
        host.waits = waits
        host.now = { [clock] in clock.now }
        host.systemZone = { [clock] in clock.zone }
        host.fireReminders = { (surfaced: [Routine], _: Date) in fired.withLock { $0 += surfaced } }
        engine = Engine(host: host)
        _ = await engine.makeScheduler()
    }

    func cleanUp() async {
        await engine.shutdown()
        try? await database.close()
        try? FileManager.default.removeItem(at: home.root)
    }
}

func reminder(_ title: String, at date: Date) -> RoutineDraft {
    RoutineDraft(name: title, prompt: "why: " + title, schedule: .once(date), zone: "UTC", action: .remind)
}

func prompt(_ name: String, every seconds: Int = 3600, zone: String? = "UTC", missed: MissedPolicy = .run) -> RoutineDraft {
    RoutineDraft(name: name, prompt: "do " + name, schedule: .every(seconds: seconds), zone: zone, missed: missed)
}
