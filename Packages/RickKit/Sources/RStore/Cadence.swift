import Foundation

/// When an agenda item is due. Wall-clock rules (`daily`) live in an IANA time zone, so a daylight-saving change moves the instant but never the clock time.
public enum Cadence: Codable, Sendable, Equatable {
    case once(Date)
    case every(seconds: Int)
    /// `weekdays` use `Calendar` numbering, 1 is Sunday; empty means every day.
    case daily(hour: Int, minute: Int, weekdays: [Int])

    public static let minimumWatchInterval = 900
    static let minimumInterval = 60, maximumInterval = 366 * 86400
    /// Times are stored to the millisecond, so an interval time less than this after `after` reads back as not after it and would run twice.
    private static let resolution: TimeInterval = 0.001
    private static let weekdayWords = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    public var repeats: Bool { if case .once = self { false } else { true } }

    func validate() throws {
        switch self {
        case .every(let seconds): guard (Self.minimumInterval...Self.maximumInterval).contains(seconds) else { throw AgendaError(String(localized: "An interval takes 1 minute to 366 days.", bundle: .module, comment: "Schedule error shown in Settings")) }
        case .daily(let hour, let minute, let weekdays):
            guard (0..<24).contains(hour), (0..<60).contains(minute), weekdays.allSatisfy({ (1...7).contains($0) }) else { throw AgendaError(String(localized: "A daily time takes hour 0-23, minute 0-59 and days from Sunday to Saturday.", bundle: .module, comment: "Schedule error shown in Settings")) }
        case .once: break
        }
    }

    /// The first due instant strictly after `after`, or nil when the cadence never fires again.
    public func next(after: Date, in zone: TimeZone) -> Date? { next(after: after, slot: nil, in: zone) }

    /// An interval counts from `slot`, a time it was due, so its times stay on one grid however late each run is, and times missed meanwhile are skipped. With no `slot` it counts from `after`.
    /// A clock time that does not exist on a daylight-saving day fires at the next valid time that day, and one that happens twice fires at the first. O(1); daily tries at most 8 days.
    func next(after: Date, slot: Date?, in zone: TimeZone) -> Date? {
        switch self {
        case .every(let seconds):
            let grid = slot ?? after, step = TimeInterval(seconds)
            return grid.addingTimeInterval(step * ((after.timeIntervalSince(grid) + Self.resolution) / step).rounded(.down) + step)
        case .once(let date): return date > after ? date : nil
        case .daily(let hour, let minute, let weekdays):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let start = calendar.startOfDay(for: after)
            for offset in 0...8 {
                guard let day = calendar.date(byAdding: .day, value: offset, to: start),
                      weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: day)),
                      let at = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day, matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward),
                      at > after else { continue }
                return at
            }
            return nil
        }
    }

    public func summary(in zone: TimeZone, locale: Locale = .current) -> String {
        switch self {
        case .every(let seconds):
            if seconds % 86400 == 0 {
                return seconds == 86400 ? String(localized: "Every day", bundle: .module, comment: "Schedule label before the time") : String(localized: "Every \(seconds / 86400) days", bundle: .module, comment: "Schedule summary")
            }
            if seconds % 3600 == 0 {
                return seconds == 3600 ? String(localized: "Every hour", bundle: .module, comment: "Schedule summary") : String(localized: "Every \(seconds / 3600) hours", bundle: .module, comment: "Schedule summary")
            }
            if seconds % 60 == 0 {
                return seconds == 60 ? String(localized: "Every minute", bundle: .module, comment: "Schedule summary") : String(localized: "Every \(seconds / 60) minutes", bundle: .module, comment: "Schedule summary")
            }
            return String(localized: "Every \(seconds) seconds", bundle: .module, comment: "Schedule summary")
        case .daily(let hour, let minute, let weekdays):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let clock = (calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? .now).formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: zone))
            let names = locale.calendar.weekdaySymbols, short = locale.calendar.shortWeekdaySymbols
            let days = Set(weekdays)
            let label = days.isEmpty || days.count == 7 ? String(localized: "Every day", bundle: .module, comment: "Schedule label before the time")
                : days == [2, 3, 4, 5, 6] ? String(localized: "Weekdays", bundle: .module, comment: "Schedule label before the time")
                : days == [1, 7] ? String(localized: "Weekends", bundle: .module, comment: "Schedule label before the time")
                : days.count == 1 ? String(localized: "\(names[days.first! - 1])s", bundle: .module, comment: "Schedule label before the time: the plural of one weekday name, such as Mondays")
                : days.sorted().map { short[$0 - 1] }.joined(separator: ", ")
            return String(localized: "\(label) at \(clock)", bundle: .module, comment: "Schedule summary; the first argument is a day label, the second a time of day")
        case .once(let date):
            let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: zone))
            return String(localized: "Once, \(when)", bundle: .module, comment: "Schedule summary; the argument is a date and time")
        }
    }

    /// The model's words for a repeat: `every 2 hours`, `daily`, `weekdays`, `weekends`, `weekly` (the day of `when`) or day names such as `mon,wed,fri`. Daily rules keep the clock time of `when`.
    public static func fromWords(_ text: String, at when: Date, zone: TimeZone) throws -> Cadence {
        let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = AgendaError("repeats takes daily, weekdays, weekends, weekly, day names such as mon,wed,fri, or every 30m, 2h, 1d.")
        let units = ["m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60, "h": 3600, "hr": 3600, "hrs": 3600, "hour": 3600, "hours": 3600, "d": 86_400, "day": 86_400, "days": 86_400]
        if let match = words.wholeMatch(of: /every\s+(\d+)\s*([a-z]+)/) {
            guard let count = Int(match.1), let unit = units[String(match.2)], count <= maximumInterval / unit else { throw invalid }
            let cadence = Cadence.every(seconds: count * unit)
            do { try cadence.validate() } catch { throw invalid }
            return cadence
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute, .weekday], from: when)
        var weekdays: Set<Int> = []
        switch words {
        case "daily", "every day", "everyday": break
        case "weekdays": weekdays = [2, 3, 4, 5, 6]
        case "weekends": weekdays = [1, 7]
        case "weekly": weekdays = [parts.weekday ?? 1]
        default:
            for word in words.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                guard word.count >= 3, let index = weekdayWords.firstIndex(of: String(word.prefix(3))) else { throw invalid }
                weekdays.insert(index + 1)
            }
        }
        return .daily(hour: parts.hour ?? 0, minute: parts.minute ?? 0, weekdays: weekdays.sorted())
    }
}
