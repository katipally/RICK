import CoreSpotlight
import Foundation

/// Where a `rick://` link, or a Spotlight result that carries one, leads. A link only shows something: it never sends a message or starts a task, since any web page can open one.
///
///     rick://open            the chat
///     rick://chat/ID         that conversation, continued in the chat
///     rick://memory[/ID]     the list of saved memories
///     rick://time-travel     the Time Travel tab
///     rick://frame/ID        that moment on the Time Travel timeline
///     rick://reminders       History > Reminders
enum DeepLink: Equatable {
    case open, chat(String), memory(fact: String?), timeTravel, frame(Int64), reminders

    static let scheme = "rick"
    private static let segment = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    init?(url: URL) {
        guard url.scheme == Self.scheme, let host = url.host() else { return nil }
        let id = url.pathComponents.dropFirst().first
        switch host {
        case "open": self = .open
        case "chat": guard let id else { return nil }; self = .chat(id)
        case "memory": self = .memory(fact: id)
        case "time-travel": self = .timeTravel
        case "frame": guard let id = id.flatMap({ Int64($0) }) else { return nil }; self = .frame(id)
        case "reminders": self = .reminders
        default: return nil
        }
    }

    /// A Spotlight result opens the app with the item's identifier, which the index sets to the item's link.
    init?(activity: NSUserActivity) {
        guard activity.activityType == CSSearchableItemActionType,
              let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, let url = URL(string: identifier) else { return nil }
        self.init(url: url)
    }

    var url: URL {
        switch self {
        case .open: Self.url("open")
        case .chat(let id): Self.url("chat", id)
        case .memory(let fact): Self.url("memory", fact)
        case .timeTravel: Self.url("time-travel")
        case .frame(let id): Self.url("frame", String(id))
        case .reminders: Self.url("reminders")
        }
    }

    private static func url(_ host: String, _ id: String? = nil) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.percentEncodedPath = id.flatMap { "/" + ($0.addingPercentEncoding(withAllowedCharacters: Self.segment) ?? "") } ?? ""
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
        case .timeTravel: services.manager.openTimeTravel()
        case .frame(let id): services.manager.openFrame(id)
        case .reminders: services.manager.openReminders()
        }
    }
}
