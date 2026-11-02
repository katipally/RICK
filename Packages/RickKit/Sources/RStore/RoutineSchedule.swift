import Foundation

public struct RoutineError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// When a routine is due. Wall-clock rules (`daily`) live in an IANA time zone, so a daylight-saving change moves the instant but never the clock time.
public enum RoutineSchedule: Codable, Sendable, Equatable {
    case every(seconds: Int)
    /// `weekdays` use `Calendar` numbering, 1 is Sunday; empty means every day.
    case daily(hour: Int, minute: Int, weekdays: [Int])
    case once(Date)

    public static let minimumInterval = 60
    public static let maximumInterval = 366 * 86400

    public func validate() throws {
        switch self {
        case .every(let seconds): guard (Self.minimumInterval...Self.maximumInterval).contains(seconds) else { throw RoutineError("An interval takes 1 minute to 366 days.") }
        case .daily(let hour, let minute, let weekdays):
            guard (0..<24).contains(hour), (0..<60).contains(minute), weekdays.allSatisfy({ (1...7).contains($0) }) else { throw RoutineError("A daily time takes hour 0-23, minute 0-59 and days from Sunday to Saturday.") }
        case .once: break
        }
    }

    /// The first due instant strictly after `after`, or nil when the schedule never fires again.
    /// A clock time that does not exist on a daylight-saving day fires at the next valid time that day, and one that happens twice fires at the first. O(1): at most 8 days are tried.
    public func next(after: Date, in zone: TimeZone) -> Date? {
        switch self {
        case .every(let seconds): return after.addingTimeInterval(TimeInterval(seconds))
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
            for (unit, size) in [("day", 86400), ("hour", 3600), ("minute", 60)] where seconds % size == 0 {
                let count = seconds / size
                return count == 1 ? "Every \(unit)" : "Every \(count) \(unit)s"
            }
            return "Every \(seconds) seconds"
        case .daily(let hour, let minute, let weekdays):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let clock = (calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? .now).formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: zone))
            let names = locale.calendar.weekdaySymbols, short = locale.calendar.shortWeekdaySymbols
            let days = Set(weekdays)
            let label = days.isEmpty || days.count == 7 ? "Every day" : days == [2, 3, 4, 5, 6] ? "Weekdays" : days == [1, 7] ? "Weekends"
                : days.count == 1 ? names[days.first! - 1] + "s" : days.sorted().map { short[$0 - 1] }.joined(separator: ", ")
            return "\(label) at \(clock)"
        case .once(let date): return "Once, " + date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: zone))
        }
    }

    // MARK: text forms for the command line

    /// `90s`, `30m`, `2h`, `1d`; a bare number is seconds.
    public static func interval(_ text: String) throws -> RoutineSchedule {
        let unit = ["s": 1, "m": 60, "h": 3600, "d": 86400][String(text.suffix(1))]
        guard let count = Int(unit == nil ? text : String(text.dropLast())), count > 0 else { throw RoutineError("--every takes a length such as 30m, 2h or 1d.") }
        let schedule = RoutineSchedule.every(seconds: count * (unit ?? 1))
        try schedule.validate()
        return schedule
    }

    /// `08:00` or `17:30`, with `days` as `weekdays`, `weekends`, `daily`, or day names such as `mon,wed,fri`.
    public static func daily(at time: String, days: String?) throws -> RoutineSchedule {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, time.split(separator: ":").count == 2 else { throw RoutineError("--at takes a 24-hour time such as 08:00.") }
        let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        var weekdays: [Int] = []
        switch days?.lowercased() {
        case nil, "daily", "everyday": break
        case "weekdays": weekdays = [2, 3, 4, 5, 6]
        case "weekends": weekdays = [1, 7]
        case let list?:
            for word in list.split(separator: ",") {
                guard let index = names.firstIndex(of: String(word.prefix(3))), word.count >= 3 else { throw RoutineError("--days takes weekdays, weekends, daily or names such as mon,wed,fri.") }
                weekdays.append(index + 1)
            }
        }
        let schedule = RoutineSchedule.daily(hour: parts[0], minute: parts[1], weekdays: Array(Set(weekdays)).sorted())
        try schedule.validate()
        return schedule
    }
}
