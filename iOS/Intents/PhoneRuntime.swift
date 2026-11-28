import AppIntents
import RHome
import RStore
import UIKit

/// What an App Intent needs from the running app. An intent runs in the app's own process, so this reaches the same object graph the screens use, building it first when the intent is what launched the app.
/// The entity queries shared with the Mac (`App/Intents/RickEntities.swift`) read it through the accessors below.
@MainActor
final class RickRuntime {
    static let shared = RickRuntime()

    func services() async throws -> AppServices {
        do { return try await AppEnvironment.shared.services() } catch { throw RickIntentError.notReady }
    }

    func graph() async throws -> AppEnvironment.Graph {
        do { return try await AppEnvironment.shared.resolve() } catch { throw RickIntentError.notReady }
    }

    /// Shows a screen. The intent that calls it asks for the foreground, so the app is coming to the front.
    func open(_ link: DeepLink) { AppDelegate.shared?.route(link) }
}

extension RickRuntime {
    func sessions() async throws -> SessionManager { try await services().sessions }
    func memory() async throws -> MemoryStore? { try await services().memory }
    func routines() async throws -> RoutineStore { try await services().routines }
    func spotlight() async throws -> SpotlightSync { try await graph().spotlight }
}

/// What an intent says when it cannot do what it was asked. Shortcuts and Siri show these words.
enum RickIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady, emptyRequest, timedOut, noMac, failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "Rick is still starting. Try again in a moment."
        case .emptyRequest: "Give Rick something to do."
        case .timedOut: "That took too long for a quick answer. Hand it to your Mac as a task, so Rick can keep working."
        case .noMac: "No Mac is connected to this iCloud account yet, so this needs a Mac that has Rick open."
        case .failed(let reason): "Rick could not finish: \(reason)"
        }
    }
}
