import AppIntents
import CoreSpotlight
import Foundation

/// Where a `rick://` link leads. A link only shows something: it never sends a message or starts a task, since any web page can open one.
///
///     rick://open            the chat
///     rick://chat/ID         that conversation, continued in the chat
///     rick://memory[/ID]     Routines > Memory, the list of saved memories
///     rick://reminders       Routines > One-time
///     rick://routines        Routines
///     rick://app/ID/COMMAND  the chat, with a request to use that App CLI command in the composer, never sent
enum DeepLink: Equatable {
    case open, chat(String), memory(fact: String?), reminders, routines, app(bundleID: String, command: String)

    static let scheme = "rick"
    private static let segment = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    init?(url: URL) {
        guard url.scheme == Self.scheme, let host = url.host() else { return nil }
        let path = url.pathComponents.dropFirst()
        let id = path.first
        switch host {
        case "open": self = .open
        case "chat": guard let id else { return nil }; self = .chat(id)
        case "memory": self = .memory(fact: id)
        case "reminders": self = .reminders
        case "routines": self = .routines
        case "app": guard path.count == 2, let command = path.last, let id else { return nil }; self = .app(bundleID: id, command: command)
        default: return nil
        }
    }

    /// Where a continued activity leads: a chat the notch showed, or a result picked in system search.
    init?(activity: NSUserActivity) {
        switch activity.activityType {
        case ChatHandoff.activityType:
            guard let id = activity.userInfo?[ChatHandoff.idKey] as? String ?? activity.appEntityIdentifier?.identifier else { return nil }
            self = .chat(id)
        case CSSearchableItemActionType:
            guard let link = (activity.userInfo?[CSSearchableItemActivityIdentifier] as? String).flatMap(URL.init(string:)) else { return nil }
            self.init(url: link)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case .open: Self.url("open")
        case .chat(let id): Self.url("chat", id)
        case .memory(let fact): Self.url("memory", fact)
        case .reminders: Self.url("reminders")
        case .routines: Self.url("routines")
        case .app(let bundleID, let command): Self.url("app", bundleID, command)
        }
    }

    private static func url(_ host: String, _ ids: String?...) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.percentEncodedPath = ids.compactMap { $0 }.map { "/" + ($0.addingPercentEncoding(withAllowedCharacters: Self.segment) ?? "") }.joined()
        return parts.url ?? URL(string: "\(scheme)://open")!
    }

    @MainActor func show() async {
        guard let services = try? await RickRuntime.shared.ready() else { return }
        switch self {
        case .open: services.manager.openChat()
        case .chat(let id):
            services.manager.openChat()
            services.chat.continueConversation(segmentID: id)
        case .memory: services.manager.openMemory()
        case .reminders: services.manager.openReminders()
        case .routines: services.manager.openRoutines()
        case .app(let bundleID, let name):
            services.manager.openChat()
            guard let map = await services.core.appConnector.store.map(for: bundleID), let command = map.command(named: name), command.enabled else { return }
            services.chat.startConversation(asking: String(localized: "Use \(command.title(in: map))") + " ")
        }
    }
}
