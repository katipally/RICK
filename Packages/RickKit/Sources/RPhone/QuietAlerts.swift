import Foundation
import RHome

/// When an alert this iPhone raises on its own may be shown. Quiet hours hold it until the window ends, unless it is the answer to something the person asked a moment ago.
public enum QuietAlerts {
    /// A turn the person started this recently is one they are still waiting on, so its alert is not held. Not measured.
    public static let waitingWindow: TimeInterval = 300

    /// The time to show an alert raised at `raised`, or nil to show it now. `startedAt` is when the person started the turn the alert answers. O(1).
    public static func releaseDate(raised: Date, startedAt: Date? = nil, settings: ProactiveSettings, calendar: Calendar = .current) -> Date? {
        if let startedAt, raised.timeIntervalSince(startedAt) < waitingWindow { return nil }
        guard settings.isQuiet(at: raised, calendar: calendar) else { return nil }
        return calendar.nextDate(after: raised, matching: DateComponents(hour: settings.quietEndMinute / 60, minute: settings.quietEndMinute % 60), matchingPolicy: .nextTime)
    }
}
