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
    /// Evaluated in the routine's zone, like `daily`.
    case cron(CronExpression)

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
        case .once, .cron: break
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
        case .cron(let cron): return cron.next(after: after, in: zone)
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
        case .cron(let cron):
            return cron.dailyShape?.summary(in: zone, locale: locale) ?? String(localized: "Cron \(cron.text)", bundle: .module, comment: "Routine schedule summary; the argument is a five-field cron expression")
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

    // MARK: text forms for routine files

    private static let weekdayWords = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    /// `every 30m`, `daily 08:00`, `weekdays 08:00`, `mon,wed,fri 17:30`, `once 2026-12-24T09:00`, or five cron fields. A once time without an offset is read in this Mac's zone.
    public static func parse(_ text: String) throws -> RoutineSchedule { try parse(text, zone: .autoupdatingCurrent) }

    /// As `parse(_:)`, with `zone` for a once time that carries no offset.
    static func parse(_ text: String, zone: TimeZone) throws -> RoutineSchedule {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let head = words.first?.lowercased() ?? "", rest = words.count == 2 ? String(words[1]).trimmingCharacters(in: .whitespaces) : ""
        switch head {
        case "every":
            guard let seconds = duration(rest) else { throw RoutineError("`every` takes a length such as 30m, 2h or 1d.") }
            let schedule = RoutineSchedule.every(seconds: seconds)
            try schedule.validate()
            return schedule
        case "once":
            guard let date = once(rest, zone: zone) else { throw RoutineError("`once` takes a date and time such as 2026-12-24T09:00.") }
            return .once(date)
        default:
            guard rest.wholeMatch(of: /\d{1,2}:\d{2}/) != nil else { return .cron(try CronExpression(trimmed)) }
            do { return try daily(at: rest, days: head) } catch let error as RoutineError where error.message.hasPrefix("--") {
                throw RoutineError("A daily time takes daily, weekdays, weekends or day names such as mon,wed,fri, then a 24-hour time such as 08:00.")
            }
        }
    }

    /// The text `parse(_:)` reads back as this schedule. A once time is in UTC.
    public var text: String { text(in: nil) }

    /// With a `zone`, a once time is written on that zone's clock when that reads back as the same instant.
    func text(in zone: TimeZone?) -> String {
        switch self {
        case .every(let seconds):
            return "every " + Self.durationText(seconds)
        case .daily(let hour, let minute, let weekdays):
            let days = Set(weekdays)
            let word = days.isEmpty || days.count == 7 ? "daily" : days == [2, 3, 4, 5, 6] ? "weekdays" : days == [1, 7] ? "weekends" : days.sorted().map { Self.weekdayWords[$0 - 1] }.joined(separator: ",")
            return "\(word) " + String(format: "%02d:%02d", hour, minute)
        case .once(let date):
            if let zone {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.timeZone = zone
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
                let clock = formatter.string(from: date)
                if Self.once(clock, zone: zone) == date { return "once " + clock }
            }
            return "once " + date.formatted(.iso8601)
        case .cron(let cron): return cron.text
        }
    }

    /// The longest whole unit that holds `seconds`, as `duration(_:)` reads it back.
    static func durationText(_ seconds: Int) -> String {
        for (unit, size) in [("d", 86400), ("h", 3600), ("m", 60)] where seconds % size == 0 { return "\(seconds / size)\(unit)" }
        return "\(seconds)s"
    }

    /// `90s`, `30m`, `2h` or `1d`, in seconds. Nil for anything else, a zero, or a length too big to count.
    static func duration(_ text: String) -> Int? {
        guard let unit = ["s": 1, "m": 60, "h": 3600, "d": 86400][String(text.suffix(1))], let count = Int(text.dropLast()), count > 0 else { return nil }
        let (seconds, overflow) = count.multipliedReportingOverflow(by: unit)
        return overflow ? nil : seconds
    }

    private static func once(_ text: String, zone: TimeZone) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2}))?(Z|[+-]\d{2}:\d{2})?/) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let offset = match.7 {
            let sign = offset.hasPrefix("-") ? -1 : 1, hours = Int(offset.dropFirst().prefix(2)) ?? 0, minutes = Int(offset.suffix(2)) ?? 0
            guard let fixed = TimeZone(secondsFromGMT: offset == "Z" ? 0 : sign * (hours * 3600 + minutes * 60)) else { return nil }
            calendar.timeZone = fixed
        } else {
            calendar.timeZone = zone
        }
        let parts = [match.1, match.2, match.3, match.4, match.5, match.6 ?? "0"].map { Int($0)! }
        guard parts[3] < 24, parts[4] < 60, parts[5] < 60,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4], second: parts[5])) else { return nil }
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return day.year == parts[0] && day.month == parts[1] && day.day == parts[2] ? date : nil
    }
}
