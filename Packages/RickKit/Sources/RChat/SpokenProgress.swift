/// When a long run should say it is still going. Silence for a while after a request reads as a hang, but chatter during a short one is noise.
/// The words come from the tool's name alone, never its arguments, so nothing private is said.
public struct SpokenProgress: Sendable {
    public static let first = Duration.seconds(3)
    public static let gap = Duration.seconds(30)
    public static let limit = 3

    /// A whole sentence per case, because a translated phrase cannot be dropped into an English frame.
    private static func sentence(for label: String) -> String {
        if let verb = DriverActivity.verb(of: label) { return sentence(for: verb) }
        switch label {
        case "shell": return String(localized: "Still running a command.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "files": return String(localized: "Still working with files.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "web": return String(localized: "Still searching the web.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "calendar": return String(localized: "Still checking your calendar.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "reminders": return String(localized: "Still checking your reminders.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "apps": return String(localized: "Still checking your apps.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "shortcuts": return String(localized: "Still running a shortcut.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "automation": return String(localized: "Still running an automation.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "mail": return String(localized: "Still working with your mail.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "messages": return String(localized: "Still working with your messages.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "meeting_search": return String(localized: "Still searching your meetings.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "chat_search": return String(localized: "Still searching your past chats.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "brief": return String(localized: "Still gathering your day.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "contacts": return String(localized: "Still looking up contacts.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "clipboard": return String(localized: "Still using the clipboard.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case _ where DriverToolNames.acting.contains(label): return String(localized: "Still using your Mac.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case _ where DriverToolNames.observation.contains(label): return String(localized: "Still looking at your screen.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "browse": return String(localized: "Still using Chrome.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "schedule": return String(localized: "Still scheduling.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "task": return String(localized: "Still working with a task.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "card": return String(localized: "Still making a card.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "board": return String(localized: "Still showing a card.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "desktop_worker": return String(localized: "Still delegating.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case "read_skill": return String(localized: "Still reading a skill.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        default: return label.hasPrefix("mcp_") ? String(localized: "Still calling a tool.", bundle: .module, comment: "Spoken aloud while a long task is still running") : String(localized: "Still working on it.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        }
    }

    private static func sentence(for verb: DriverActivity.Verb) -> String {
        return switch verb {
        case .click: String(localized: "Still clicking.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .type: String(localized: "Still typing.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .press: String(localized: "Still pressing keys.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .scroll: String(localized: "Still scrolling.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .drag: String(localized: "Still dragging.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .open: String(localized: "Still opening an app.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .menu: String(localized: "Still choosing from a menu.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .window, .raise: String(localized: "Still arranging windows.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .readWindow: String(localized: "Still reading a window.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .readScreen: String(localized: "Still looking at your screen.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .look: String(localized: "Still looking around.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .move: String(localized: "Still moving the pointer.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .check: String(localized: "Still checking the result.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        case .replay: String(localized: "Still replaying a skill.", bundle: .module, comment: "Spoken aloud while a long task is still running")
        }
    }

    private var count = 0
    private var last: ContinuousClock.Instant?

    public init() {}

    /// What to say now, or nil. `label` is the tool running (empty when none), `elapsed` the run's age, and `spokenSoFar` true once the run's own words are being read,
    /// when a progress note would only talk over them.
    public mutating func note(label: String, elapsed: Duration, spokenSoFar: Bool, now: ContinuousClock.Instant = .now) -> String? {
        guard !spokenSoFar, count < Self.limit, elapsed >= Self.first, last.map({ now - $0 >= Self.gap }) ?? true else { return nil }
        count += 1
        last = now
        return Self.sentence(for: label)
    }
}
