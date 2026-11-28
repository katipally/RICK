import AppIntents
import REngine
import RHome
import RStore

/// What an App Intent or a deep link needs from the running app. The app publishes it once startup has finished; one that arrives first waits for it.
@MainActor
final class RickRuntime {
    struct Services {
        let core: RickCore
        let engine: Engine
        let chat: ChatStore
        let manager: NotchScreenManager
        let spotlight: SpotlightSync
        let stopEverything: () async -> Void
    }

    static let shared = RickRuntime()
    /// Longest a request waits for a cold start, where the database, the engine socket and the voice stack come up first.
    static let startupWait = Duration.seconds(30)
    private(set) var services: Services?

    func publish(_ services: Services) { self.services = services }

    func ready() async throws -> Services {
        let deadline = ContinuousClock.now + Self.startupWait
        while services == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        guard let services else { throw RickIntentError.notReady }
        return services
    }
}

/// What an intent says when it cannot do what it was asked. Shortcuts and Siri show these words.
enum RickIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady, noModel(String), emptyRequest, timedOut, failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "Rick is still starting. Try again in a moment."
        case .noModel(let detail): "Rick has no model to answer with right now. \(detail)"
        case .emptyRequest: "Give Rick something to do."
        case .timedOut: "That took too long for a quick answer. Ask again as a task, so Rick can keep working in the background."
        case .failed(let reason): "Rick could not finish: \(reason)"
        }
    }
}

extension RickRuntime {
    func sessions() async throws -> SessionManager { try await ready().chat.sessions }
    func memory() async throws -> MemoryStore? { try await ready().core.toolSystem.memory }
    func routines() async throws -> RoutineStore { try await ready().core.routineStore }
    /// The one Run now: the same start as the Routines tab, the CLI and an iPhone's request, so a run never moves the routine's schedule.
    func startRoutine(_ id: String) async throws {
        let core = try await ready().core
        guard let delegate = core.delegate else { throw RickIntentError.notReady }
        _ = try await core.routineStore.startNow(id, via: delegate)
    }
    func spotlight() async throws -> SpotlightSync { try await ready().spotlight }
}
