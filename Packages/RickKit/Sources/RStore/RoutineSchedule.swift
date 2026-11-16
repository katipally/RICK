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
    /// Times are stored to the millisecond, so an interval time less than this after `after` reads back as not after it and would run twice.
    private static let resolution: TimeInterval = 0.001
    public static let maximumInterval = 366 * 86400

    public var repeats: Bool { if case .once = self { false } else { true } }

    public func validate() throws {
        switch self {
        case .every(let seconds): guard (Self.minimumInterval...Self.maximumInterval).contains(seconds) else { throw RoutineError(String(localized: "An interval takes 1 minute to 366 days.", bundle: .module, comment: "Routine schedule error shown in Settings")) }
        case .daily(let hour, let minute, let weekdays):
            guard (0..<24).contains(hour), (0..<60).contains(minute), weekdays.allSatisfy({ (1...7).contains($0) }) else { throw RoutineError(String(localized: "A daily time takes hour 0-23, minute 0-59 and days from Sunday to Saturday.", bundle: .module, comment: "Routine schedule error shown in Settings")) }
        case .once: break
        }
    }

    /// The first due instant strictly after `after`, or nil when the schedule never fires again.
    /// An interval counts from `slot`, a time it was due, so its times stay on one grid however late each run is, and times missed meanwhile are skipped. With no `slot` it counts from `after`.
    /// A clock time that does not exist on a daylight-saving day fires at the next valid time that day, and one that happens twice fires at the first. O(1): at most 8 days are tried.
    public func next(after: Date, slot: Date? = nil, in zone: TimeZone) -> Date? {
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
                return seconds == 86400 ? String(localized: "Every day", bundle: .module, comment: "Routine schedule label before the time") : String(localized: "Every \(seconds / 86400) days", bundle: .module, comment: "Routine schedule summary")
            }
            if seconds % 3600 == 0 {
                return seconds == 3600 ? String(localized: "Every hour", bundle: .module, comment: "Routine schedule summary") : String(localized: "Every \(seconds / 3600) hours", bundle: .module, comment: "Routine schedule summary")
            }
            if seconds % 60 == 0 {
                return seconds == 60 ? String(localized: "Every minute", bundle: .module, comment: "Routine schedule summary") : String(localized: "Every \(seconds / 60) minutes", bundle: .module, comment: "Routine schedule summary")
            }
            return String(localized: "Every \(seconds) seconds", bundle: .module, comment: "Routine schedule summary")
        case .daily(let hour, let minute, let weekdays):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let clock = (calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? .now).formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: zone))
            let names = locale.calendar.weekdaySymbols, short = locale.calendar.shortWeekdaySymbols
            let days = Set(weekdays)
            let label = days.isEmpty || days.count == 7 ? String(localized: "Every day", bundle: .module, comment: "Routine schedule label before the time")
                : days == [2, 3, 4, 5, 6] ? String(localized: "Weekdays", bundle: .module, comment: "Routine schedule label before the time")
                : days == [1, 7] ? String(localized: "Weekends", bundle: .module, comment: "Routine schedule label before the time")
                : days.count == 1 ? String(localized: "\(names[days.first! - 1])s", bundle: .module, comment: "Routine schedule label before the time: the plural of one weekday name, such as Mondays")
                : days.sorted().map { short[$0 - 1] }.joined(separator: ", ")
            return String(localized: "\(label) at \(clock)", bundle: .module, comment: "Routine schedule summary; the first argument is a day label, the second a time of day")
        case .once(let date):
            let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: zone))
            return String(localized: "Once, \(when)", bundle: .module, comment: "Routine schedule summary; the argument is a date and time")
        }
    }

    // MARK: text forms for the command line

    /// `90s`, `30m`, `2h`, `1d`; a bare number is seconds.
    public static func interval(_ text: String) throws -> RoutineSchedule {
        let unit = ["s": 1, "m": 60, "h": 3600, "d": 86400][String(text.suffix(1))]
        guard let count = Int(unit == nil ? text : String(text.dropLast())), count > 0 else { throw RoutineError("--every takes a length such as 30m, 2h or 1d.") }
        let (seconds, overflow) = count.multipliedReportingOverflow(by: unit ?? 1)
        let schedule = RoutineSchedule.every(seconds: overflow ? .max : seconds)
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
