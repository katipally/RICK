import CoreSpotlight
import Foundation

/// Where a `rick://` link leads on the iPhone. A link only shows something: it never sends a message or starts a task, since any web page can open one. One it does not know opens the home screen.
///
///     rick://open              the main chat
///     rick://new               a new side chat, ready to type in
///     rick://voice             the voice screen, which waits for the person to speak
///     rick://camera            the main chat with the camera open
///     rick://photos            the main chat with the photo picker open
///     rick://chat/ID           that chat; the main chat when it no longer exists
///     rick://task/ID           that Mac task
///     rick://approval[/ID]     the request of that task, or the newest waiting one
///     rick://memory[/ID]       Memory
///     rick://routines          Routines (also rick://reminders)
///     rick://routine/ID        Routines, scrolled to that routine and open
///     rick://goals             Goals
///     rick://settings[/model|appearance|devices]
enum DeepLink: Equatable {
    case open, newChat, voice, camera, photos, chat(String), task(String), approval(task: String?), memory(fact: String?), routines, routine(String), goals, settings(Section?)

    enum Section: String { case model, appearance, devices }

    static let scheme = "rick"
    private static let segment = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    /// Nil only for a URL that is not Rick's.
    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        let id = url.pathComponents.dropFirst().first
        switch url.host()?.lowercased() {
        case "new": self = .newChat
        case "voice": self = .voice
        case "camera": self = .camera
        case "photos": self = .photos
        case "chat": self = id.map(DeepLink.chat) ?? .open
        case "task": self = id.map(DeepLink.task) ?? .open
        case "approval": self = .approval(task: id)
        case "memory": self = .memory(fact: id)
        case "reminders", "routines": self = .routines
        case "routine": self = id.map(DeepLink.routine) ?? .routines
        case "goals": self = .goals
        case "settings": self = .settings(id.flatMap { Section(rawValue: $0.lowercased()) })
        default: self = .open
        }
    }

    /// A result picked in system search, or a chat handed off from another device.
    init?(activity: NSUserActivity) {
        guard activity.activityType == CSSearchableItemActionType,
              let link = (activity.userInfo?[CSSearchableItemActivityIdentifier] as? String).flatMap(URL.init(string:)) else { return nil }
        self.init(url: link)
    }

    var url: URL {
        switch self {
        case .open: Self.url("open")
        case .newChat: Self.url("new")
        case .voice: Self.url("voice")
        case .camera: Self.url("camera")
        case .photos: Self.url("photos")
        case .chat(let id): Self.url("chat", id)
        case .task(let id): Self.url("task", id)
        case .approval(let task): Self.url("approval", task)
        case .memory(let fact): Self.url("memory", fact)
        case .routines: Self.url("routines")
        case .routine(let id): Self.url("routine", id)
        case .goals: Self.url("goals")
        case .settings(let section): Self.url("settings", section?.rawValue)
        }
    }

    private static func url(_ host: String, _ ids: String?...) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.percentEncodedPath = ids.compactMap { $0 }.map { "/" + ($0.addingPercentEncoding(withAllowedCharacters: Self.segment) ?? "") }.joined()
        return parts.url ?? URL(string: "\(scheme)://open")!
    }
}
