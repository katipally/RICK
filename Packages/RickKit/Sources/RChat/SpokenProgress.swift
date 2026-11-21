/// When a long run should say it is still going. Silence for a while after a request reads as a hang, but chatter during a short one is noise.
/// The words come from the tool's name alone, never its arguments, so nothing private is said.
public struct SpokenProgress: Sendable {
    public static let first = Duration.seconds(3)
    public static let gap = Duration.seconds(30)
    public static let limit = 3

    /// A whole sentence per case, because a translated phrase cannot be dropped into an English frame.
    private static func sentence(for label: String) -> String {
        let comment: StaticString = "Spoken aloud while a long task is still running"
        if let verb = DriverActivity.verb(of: label) { return sentence(for: verb) }
        switch label {
        case "shell": return String(localized: "Still running a command.", bundle: .module, comment: comment)
        case "files": return String(localized: "Still working with files.", bundle: .module, comment: comment)
        case "web": return String(localized: "Still searching the web.", bundle: .module, comment: comment)
        case "calendar": return String(localized: "Still checking your calendar.", bundle: .module, comment: comment)
        case "reminders": return String(localized: "Still checking your reminders.", bundle: .module, comment: comment)
        case "apps": return String(localized: "Still checking your apps.", bundle: .module, comment: comment)
        case "shortcuts": return String(localized: "Still running a shortcut.", bundle: .module, comment: comment)
        case "automation": return String(localized: "Still running an automation.", bundle: .module, comment: comment)
        case "mail": return String(localized: "Still working with your mail.", bundle: .module, comment: comment)
        case "messages": return String(localized: "Still working with your messages.", bundle: .module, comment: comment)
        case "meeting_search": return String(localized: "Still searching your meetings.", bundle: .module, comment: comment)
        case "chat_search": return String(localized: "Still searching your past chats.", bundle: .module, comment: comment)
        case "brief": return String(localized: "Still gathering your day.", bundle: .module, comment: comment)
        case "contacts": return String(localized: "Still looking up contacts.", bundle: .module, comment: comment)
        case "clipboard": return String(localized: "Still using the clipboard.", bundle: .module, comment: comment)
        case _ where DriverToolNames.acting.contains(label): return String(localized: "Still using your Mac.", bundle: .module, comment: comment)
        case _ where DriverToolNames.observation.contains(label): return String(localized: "Still looking at your screen.", bundle: .module, comment: comment)
        case "browse": return String(localized: "Still using Chrome.", bundle: .module, comment: comment)
        case "schedule": return String(localized: "Still scheduling.", bundle: .module, comment: comment)
        case "task": return String(localized: "Still working with a task.", bundle: .module, comment: comment)
        case "card": return String(localized: "Still making a card.", bundle: .module, comment: comment)
        case "board": return String(localized: "Still marking your screen.", bundle: .module, comment: comment)
        case "verify": return String(localized: "Still checking the result.", bundle: .module, comment: comment)
        case "desktop_worker": return String(localized: "Still delegating.", bundle: .module, comment: comment)
        case "read_skill": return String(localized: "Still reading a skill.", bundle: .module, comment: comment)
        default: return label.hasPrefix("mcp_") ? String(localized: "Still calling a tool.", bundle: .module, comment: comment) : String(localized: "Still working on it.", bundle: .module, comment: comment)
        }
    }

    private static func sentence(for verb: DriverActivity.Verb) -> String {
        let comment: StaticString = "Spoken aloud while a long task is still running"
        return switch verb {
        case .click: String(localized: "Still clicking.", bundle: .module, comment: comment)
        case .type: String(localized: "Still typing.", bundle: .module, comment: comment)
        case .press: String(localized: "Still pressing keys.", bundle: .module, comment: comment)
        case .scroll: String(localized: "Still scrolling.", bundle: .module, comment: comment)
        case .drag: String(localized: "Still dragging.", bundle: .module, comment: comment)
        case .open: String(localized: "Still opening an app.", bundle: .module, comment: comment)
        case .menu: String(localized: "Still choosing from a menu.", bundle: .module, comment: comment)
        case .window, .raise: String(localized: "Still arranging windows.", bundle: .module, comment: comment)
        case .readWindow: String(localized: "Still reading a window.", bundle: .module, comment: comment)
        case .readScreen: String(localized: "Still looking at your screen.", bundle: .module, comment: comment)
        case .look: String(localized: "Still looking around.", bundle: .module, comment: comment)
        case .move: String(localized: "Still moving the pointer.", bundle: .module, comment: comment)
        case .check: String(localized: "Still checking the result.", bundle: .module, comment: comment)
        case .replay: String(localized: "Still replaying a skill.", bundle: .module, comment: comment)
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
