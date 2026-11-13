import RHome
import RTools

/// Which pills Rick reads aloud when they appear: ones the person is waiting on, never habits, memories or drafts offered in passing.
@MainActor
enum SpokenProactive {
    private static let kinds: Set<Suggestion.Kind> = [.meeting, .reminder, .followUp]

    /// A timer is something the person asked for, so it is read whenever it shows, even when the nudge speech switch is off.
    static func isTimer(_ suggestion: Suggestion) -> Bool { suggestion.kind == .reminder && suggestion.title.hasPrefix(SystemTool.timerPrefix) }

    static func line(for suggestion: Suggestion) -> String? {
        guard kinds.contains(suggestion.kind) else { return nil }
        return isTimer(suggestion) ? String(localized: "Timer done: \(String(suggestion.title.dropFirst(SystemTool.timerPrefix.count)))") : suggestion.title
    }
}
