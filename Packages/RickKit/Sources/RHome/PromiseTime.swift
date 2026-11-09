import Foundation

/// Turns the vague times people write ("by Friday", "tomorrow", "end of day") into one concrete moment, in the calendar and time zone given. Pure: nothing here reads the clock.
///
/// Defaults: a weekday or a date is 10:00, tomorrow and next week are 9:00, end of day and today are 17:00, the weekend is Saturday 10:00, end of week is Friday 17:00. A time said outright
/// ("at 3pm") replaces the default, and so does a part of the day (morning 9:00, afternoon 14:00, evening 18:00, tonight 19:00). A moment already past rolls to the next one:
/// the next week for a weekday, the next day for a time of day. "Next Friday" is the first Friday after today. A calendar date already past is stale and gives nil.
public enum PromiseTime {
    private static let days = ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7,
                               "mon": 2, "tue": 3, "tues": 3, "wed": 4, "thu": 5, "thur": 5, "thurs": 5, "fri": 6]
    private static let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]
    private static let monthWords = "jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?"
    private static let dayWords = "monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tues?|wed|thu(?:rs?)?|fri"
    private static let units: [String: Calendar.Component] = ["minute": .minute, "min": .minute, "hour": .hour, "hr": .hour, "day": .day, "week": .weekOfYear]

    private static let clock = NSRegularExpression.constant(#"\b(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)(?![a-z])|\bat\s+(\d{1,2}):(\d{2})\b"#)
    private static let relative = NSRegularExpression.constant(#"\bin\s+(\d{1,3})\s*(minute|min|hour|hr|day|week)s?\b"#)
    private static let weekday = NSRegularExpression.constant(#"\b(next\s+)?(\#(dayWords))\b\.?"#)
    private static let isoDate = NSRegularExpression.constant(#"\b(\d{4})-(\d{2})-(\d{2})\b"#)
    private static let monthDay = NSRegularExpression.constant(#"\b(\#(monthWords))\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b"#)
    private static let dayMonth = NSRegularExpression.constant(#"\b(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?(\#(monthWords))\b"#)

    /// The moment the text names, strictly after `now`, or nil when it names none (or only a date already past). The first time phrase found decides; O(length of the text).
    public static func when(in text: String, now: Date, calendar: Calendar) -> Date? {
        let lower = text.lowercased()
        let clockTime = explicitTime(in: lower)
        let part = partOfDay(in: lower)
        let hm = clockTime ?? part
        func next(_ parts: DateComponents) -> Date? { calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime) }
        func at(_ day: Date, _ fallback: (Int, Int)) -> Date? {
            let (hour, minute) = hm ?? fallback
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day, matchingPolicy: .nextTime)
        }
        func rolled(_ date: Date?) -> Date? { date.flatMap { $0 > now ? $0 : calendar.date(byAdding: .day, value: 1, to: $0).flatMap { later in later > now ? later : nil } } }
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!

        if let match = relative.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)), let count = Int(lower[match.range(at: 1)]), let unit = units[lower[match.range(at: 2)]] {
            guard let moment = calendar.date(byAdding: unit, value: count, to: now) else { return nil }
            return unit == .day || unit == .weekOfYear ? at(calendar.startOfDay(for: moment), (10, 0)).flatMap { $0 > now ? $0 : moment } : moment
        }
        if let match = isoDate.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let day = calendar.date(from: DateComponents(year: Int(lower[match.range(at: 1)]), month: Int(lower[match.range(at: 2)]), day: Int(lower[match.range(at: 3)]))) {
            return at(day, (10, 0)).flatMap { $0 > now ? $0 : nil }
        }
        if let (month, day) = monthAndDay(in: lower) {
            let (hour, minute) = hm ?? (10, 0)
            return next(DateComponents(month: month, day: day, hour: hour, minute: minute, second: 0))
        }
        if lower.contains("tomorrow") { return at(tomorrow, (9, 0)) }
        if let match = weekday.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)), let number = days[lower[match.range(at: 2)]] {
            let (hour, minute) = hm ?? (10, 0)
            let after = match.range(at: 1).location == NSNotFound ? now : max(now, tomorrow.addingTimeInterval(-1))
            return calendar.nextDate(after: after, matching: DateComponents(hour: hour, minute: minute, second: 0, weekday: number), matchingPolicy: .nextTime)
        }
        if lower.contains("next week") { return next(DateComponents(hour: hm?.0 ?? 9, minute: hm?.1 ?? 0, second: 0, weekday: 2)) }
        if lower.contains("weekend") { return next(DateComponents(hour: hm?.0 ?? 10, minute: hm?.1 ?? 0, second: 0, weekday: 7)) }
        if lower.contains("end of the week") || lower.contains("end of week") || lower.contains(/\beow\b/) { return next(DateComponents(hour: hm?.0 ?? 17, minute: hm?.1 ?? 0, second: 0, weekday: 6)) }
        if lower.contains("end of the day") || lower.contains("end of day") || lower.contains("close of business") || lower.contains(/\b(?:eod|cob)\b/) { return rolled(at(today, (17, 0))) }
        if lower.contains(/\b(?:today|tonight)\b/) || part != nil { return rolled(at(today, (17, 0))) }
        return clockTime.flatMap { rolled(calendar.date(bySettingHour: $0.0, minute: $0.1, second: 0, of: today, matchingPolicy: .nextTime)) }
    }

    /// A date alone, such as a digest item's due day, as a moment: 10:00 that day, or 17:00 when today's 10:00 has passed. Nil once the day is over.
    public static func moment(on day: Date, now: Date, calendar: Calendar) -> Date? {
        let start = calendar.startOfDay(for: day)
        return [10, 17].lazy.compactMap { calendar.date(bySettingHour: $0, minute: 0, second: 0, of: start, matchingPolicy: .nextTime) }.first { $0 > now }
    }

    private static func explicitTime(in text: String) -> (Int, Int)? {
        let range = NSRange(text.startIndex..., in: text)
        if text.contains(/\bnoon\b/) { return (12, 0) }
        guard let match = clock.firstMatch(in: text, range: range) else { return nil }
        if match.range(at: 1).location != NSNotFound, var hour = Int(text[match.range(at: 1)]), (1...12).contains(hour) {
            let minute = match.range(at: 2).location == NSNotFound ? 0 : Int(text[match.range(at: 2)]) ?? 0
            guard (0..<60).contains(minute) else { return nil }
            hour = hour % 12 + (text[match.range(at: 3)].hasPrefix("p") ? 12 : 0)
            return (hour, minute)
        }
        guard match.range(at: 4).location != NSNotFound, let hour = Int(text[match.range(at: 4)]), let minute = Int(text[match.range(at: 5)]), (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return (hour, minute)
    }

    private static func partOfDay(in text: String) -> (Int, Int)? {
        if text.contains("tonight") { return (19, 0) }
        if text.contains("morning") { return (9, 0) }
        if text.contains("afternoon") { return (14, 0) }
        if text.contains("evening") { return (18, 0) }
        return nil
    }

    private static func monthAndDay(in text: String) -> (Int, Int)? {
        let range = NSRange(text.startIndex..., in: text)
        let found: (String, String)?
        if let match = monthDay.firstMatch(in: text, range: range) { found = (text[match.range(at: 1)], text[match.range(at: 2)]) }
        else if let match = dayMonth.firstMatch(in: text, range: range) { found = (text[match.range(at: 2)], text[match.range(at: 1)]) }
        else { found = nil }
        guard let (name, number) = found, let month = months[String(name.prefix(3))], let day = Int(number), (1...31).contains(day) else { return nil }
        return (month, day)
    }
}

private extension String {
    subscript(range: NSRange) -> String { Range(range, in: self).map { String(self[$0]) } ?? "" }
}
