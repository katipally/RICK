import RHome
import RTools

/// Which pills Rick reads aloud when they appear: ones the person is waiting on, never habits, memories or drafts offered in passing.
@MainActor
enum SpokenProactive {
    private static let kinds: Set<Suggestion.Kind> = [.meeting, .reminder, .followUp]

    /// A timer is something the person asked for, so it is read whenever it shows, even when the nudge speech switch is off.
    static func isTimer(_ suggestion: Suggestion) -> Bool { suggestion.kind == .reminder && suggestion.id.hasPrefix(ReminderFiring.timerIDPrefix) }

    /// A reminder that came up late, as after a sleep, is shown but not read: it did not just happen.
    static func line(for suggestion: Suggestion) -> String? { kinds.contains(suggestion.kind) && !suggestion.id.hasPrefix(ReminderFiring.lateIDPrefix) ? suggestion.title : nil }
}
