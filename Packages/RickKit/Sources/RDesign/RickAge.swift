import Foundation

/// How far a date is from now decides how it is written: wording while it is close, a weekday for the rest of the week, then the date.
/// Past and future dates are alike, and a date that is not finite or is absurdly far lands in `.distant`.
public enum RickAge: Equatable, Sendable {
    /// Under a minute either way.
    case now
    /// The locale's own relative wording: "22 min. ago", "yesterday", "in 3 hr.".
    case relative
    /// Within the week: "Tue".
    case weekday
    /// Within the year: "Nov 19".
    case date
    /// A year or more: "Nov 19, 2024".
    case distant

    private static let minute: TimeInterval = 60
    private static let hour = 60 * minute
    private static let day = 24 * hour
    private static let edges: [TimeInterval] = [minute, 2 * day, 7 * day, 365 * day]

    public init(of date: Date, at now: Date) {
        let gap = abs(now.timeIntervalSince(date))
        guard let band = Self.edges.firstIndex(where: { gap < $0 }) else { self = .distant; return }
        self = [.now, .relative, .weekday, .date][band]
    }

    /// Seconds from `now` until `date` reads differently, or nil once it never will: the next whole minute, hour or day of its distance
    /// while it reads as wording, or the moment it crosses into another form. O(edges).
    public static func nextChange(of date: Date, at now: Date) -> TimeInterval? {
        let signed = now.timeIntervalSince(date)
        let gap = abs(signed)
        guard gap.isFinite else { return nil }
        let isPast = signed >= 0
        let crossing = isPast ? edges.first { $0 > gap }.map { $0 - gap } : edges.last { $0 < gap }.map { gap - $0 }
        let step = gap < hour ? minute : gap < day ? hour : day
        let tick = gap < edges[1] ? (isPast ? step - gap.truncatingRemainder(dividingBy: step) : gap.truncatingRemainder(dividingBy: step)) : nil
        return [crossing, tick].compactMap { $0 }.min().map { max($0 + 0.05, 1) }
    }
}
