/// When a long run should say it is still going. Silence for a while after a request reads as a hang, but chatter during a short one is noise.
/// The words come from the tool's name alone, never its arguments, so nothing private is said.
public struct SpokenProgress: Sendable {
    public static let first = Duration.seconds(20)
    public static let gap = Duration.seconds(30)
    public static let limit = 3

    private static let phrases = [
        "shell": "running a command", "files": "working with files", "web": "searching the web", "calendar": "checking your calendar",
        "reminders": "checking your reminders", "apps": "checking your apps", "shortcuts": "running a shortcut", "mail": "working with your mail",
        "messages": "working with your messages", "contacts": "looking up contacts", "clipboard": "using the clipboard", "computer": "using your Mac",
        "act": "using your Mac", "decide": "using your Mac", "observe": "looking at your screen", "screen_context": "looking at your screen",
        "window_dom": "using the browser", "verify": "checking the result", "verify_task": "checking the result", "verify_window_dom": "checking the result",
        "desktop_worker": "delegating", "read_skill": "reading a skill", "find_mcp_tools": "calling a tool", "call_mcp_tool": "calling a tool"
    ]

    private var count = 0
    private var last: ContinuousClock.Instant?

    public init() {}

    /// What to say now, or nil. `label` is the tool running (empty when none), `elapsed` the run's age, and `spokenSoFar` true once the run's own words are being read,
    /// when a progress note would only talk over them.
    public mutating func note(label: String, elapsed: Duration, spokenSoFar: Bool, now: ContinuousClock.Instant = .now) -> String? {
        guard !spokenSoFar, count < Self.limit, elapsed >= Self.first, last.map({ now - $0 >= Self.gap }) ?? true else { return nil }
        count += 1
        last = now
        let phrase = Self.phrases[label] ?? (label.hasPrefix("mcp_") ? "calling a tool" : nil)
        return phrase.map { "Still \($0)." } ?? "Still working on it."
    }
}
