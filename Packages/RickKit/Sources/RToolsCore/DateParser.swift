import Foundation
import RChat

/// Turns ISO 8601 and short natural phrases into dates in the user's calendar and time zone.
package struct DateParser: Sendable {
    /// A day or longer span (`hasTime == false`) or a single moment (`start == end`).
    package struct Span: Equatable {
        package var start: Date
        package var end: Date
        package var hasTime: Bool
    }

    package var calendar: Calendar
    package var now: Date

    package init(calendar: Calendar, now: Date) { self.calendar = calendar; self.now = now }

    /// No date is written longer than this; past it the system's detector would spend seconds reading a pasted page.
    static let longestPhrase = 200
    static let hint = "Use ISO 8601 (2026-10-29T15:00) or words like today, tomorrow, this week, friday 6pm."

    package func parse(_ raw: String) throws -> Span {
        guard raw.utf8.count <= Self.longestPhrase, let span = resolve(raw) ?? detected(raw) else { throw ChatError.invalidRequest("Could not understand date “\(Page.clip(raw, 40))”. \(Self.hint)") }
        return span
    }

    /// The window a list or search covers. No start means today. One day word covers the whole span; an end extends it.
    package func window(start: String?, end: String?) throws -> (from: Date, to: Date) {
        let first = try start.nonEmpty.map(parse) ?? parse("today")
        guard let end = end.nonEmpty else {
            return (first.start, first.hasTime ? first.start.addingTimeInterval(86_400) : first.end)
        }
        let last = try parse(end)
        guard last.end > first.start else { throw ChatError.invalidRequest("The end is before the start.") }
        return (first.start, last.end)
    }

    /// Any other language or date shape the system's own detector reads, in the person's locale. Only a phrase that is a date from end to end counts, so a sentence with a date in it is not guessed at.
    /// The detector measures relative words ("demain") from the system clock and reads a time in the system zone, not `now` or `calendar`.
    private func detected(_ raw: String) -> Span? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Numeric ISO and clock shapes were judged above; a malformed one stays rejected instead of being reinterpreted.
        guard !text.isEmpty, !text.contains(/^\d{1,4}[-:]\d/), let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
              let match = detector.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), match.range.length == (text as NSString).length, let date = match.date else { return nil }
        // A phrase with no time reads as midnight, or as noon in the system zone, so noon counts as a time only when the words name one.
        let clock = calendar.dateComponents([.hour, .minute], from: date)
        guard clock != DateComponents(hour: 0, minute: 0), clock != DateComponents(hour: 12, minute: 0) || text.contains(/[:.]\d|\d\s*[ap]\.?m|noon|midday|midi|mittag|mediod/.ignoresCase()) else {
            let start = calendar.startOfDay(for: date)
            return Span(start: start, end: calendar.date(byAdding: .day, value: 1, to: start) ?? start, hasTime: false)
        }
        return Span(start: date, end: date, hasTime: true)
    }

    private func resolve(_ raw: String) -> Span? {
        let text = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let iso = iso(raw.trimmingCharacters(in: .whitespacesAndNewlines)) { return iso }
        if text == "now" { return Span(start: now, end: now, hasTime: true) }
        if let match = text.wholeMatch(of: /in\s+(\d+)\s*(minutes?|mins?|hours?|hrs?|days?|weeks?)/), let n = Int(match.1) {
            let unit: Calendar.Component = switch match.2.first { case "m": .minute; case "h": .hour; case "d": .day; default: .weekOfYear }
            let moment = calendar.date(byAdding: unit, value: n, to: now) ?? now
            return Span(start: moment, end: moment, hasTime: true)
        }
        if let match = text.wholeMatch(of: /next\s+(\d+)\s+(days?|weeks?)/), let n = Int(match.1) {
            let start = calendar.startOfDay(for: now)
            let end = calendar.date(byAdding: match.2.hasPrefix("d") ? .day : .weekOfYear, value: n, to: start) ?? start
            return Span(start: start, end: end, hasTime: false)
        }
        var rest = text
        var day: Span?
        for (phrase, make) in phrases where rest.hasPrefix(phrase) && (rest.count == phrase.count || !rest[rest.index(rest.startIndex, offsetBy: phrase.count)].isLetter) {
            day = make(self)
            rest = String(rest.dropFirst(phrase.count))
            break
        }
        if day == nil, let match = rest.firstMatch(of: /^(?:(next|this|on)\s+)?(sunday|sun|monday|mon|tuesday|tues|tue|wednesday|wed|thursday|thurs|thur|thu|friday|fri|saturday|sat)\b/) {
            day = weekday(String(match.2), strictlyAfterToday: match.1 == "next")
            rest = String(rest.dropFirst(match.0.count))
        }
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,@")).replacing(/^at\s+/, with: "")
        guard !rest.isEmpty else { return day }
        guard let (hour, minute) = clock(rest) else { return nil }
        let base = day?.start ?? calendar.startOfDay(for: now)
        guard var moment = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) else { return nil }
        // A bare "6pm" that already passed means the next one.
        if day == nil, moment < now { moment = calendar.date(byAdding: .day, value: 1, to: moment) ?? moment }
        return Span(start: moment, end: moment, hasTime: true)
    }

    private var phrases: [(String, @Sendable (DateParser) -> Span)] {
        [("today", { $0.days(0) }), ("tomorrow", { $0.days(1) }), ("yesterday", { $0.days(-1) }),
         ("this week", { $0.interval(.weekOfYear, 0) }), ("next week", { $0.interval(.weekOfYear, 1) }), ("last week", { $0.interval(.weekOfYear, -1) }),
         ("this month", { $0.interval(.month, 0) }), ("next month", { $0.interval(.month, 1) }), ("last month", { $0.interval(.month, -1) })]
    }

    private func days(_ offset: Int) -> Span {
        let start = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)) ?? now
        return Span(start: start, end: calendar.date(byAdding: .day, value: 1, to: start) ?? start, hasTime: false)
    }

    private func interval(_ unit: Calendar.Component, _ offset: Int) -> Span {
        let shifted = calendar.date(byAdding: unit, value: offset, to: now) ?? now
        let interval = calendar.dateInterval(of: unit, for: shifted) ?? DateInterval(start: shifted, duration: 86_400)
        return Span(start: interval.start, end: interval.end, hasTime: false)
    }

    private func weekday(_ name: String, strictlyAfterToday: Bool) -> Span? {
        guard let index = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"].firstIndex(of: String(name.prefix(3))) else { return nil }
        let today = calendar.startOfDay(for: now)
        let anchor = strictlyAfterToday ? today : today.addingTimeInterval(-1)
        guard let start = calendar.nextDate(after: anchor, matching: DateComponents(weekday: index + 1), matchingPolicy: .nextTime) else { return nil }
        return Span(start: start, end: calendar.date(byAdding: .day, value: 1, to: start) ?? start, hasTime: false)
    }

    /// "6pm", "6:30 pm", "18:00", "noon", "midnight".
    private func clock(_ text: String) -> (Int, Int)? {
        if text == "noon" { return (12, 0) }
        if text == "midnight" { return (0, 0) }
        guard let match = text.wholeMatch(of: /(\d{1,2})(?::(\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)?/), let hour = Int(match.1) else { return nil }
        let minute = match.2.flatMap { Int($0) } ?? 0
        guard minute < 60 else { return nil }
        guard let meridiem = match.3 else { return hour < 24 ? (hour, minute) : nil }
        guard (1...12).contains(hour) else { return nil }
        return (hour % 12 + (meridiem.hasPrefix("p") ? 12 : 0), minute)
    }

    private func iso(_ text: String) -> Span? {
        if let date = try? Date(text, strategy: .iso8601) { return Span(start: date, end: date, hasTime: true) }
        let normalized = text.replacing(/\s+/, with: "T", maxReplacements: 1)
        guard let match = normalized.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2}))?)?/),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3) else { return nil }
        var parts = DateComponents(year: year, month: month, day: day)
        guard let dayStart = calendar.date(from: parts), calendar.dateComponents([.month], from: dayStart).month == month else { return nil }
        guard let hour = match.4.flatMap({ Int($0) }), let minute = match.5.flatMap({ Int($0) }) else {
            return Span(start: dayStart, end: calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart, hasTime: false)
        }
        let second = match.6.flatMap { Int($0) } ?? 0
        guard hour < 24, minute < 60, second < 60 else { return nil }
        parts.hour = hour; parts.minute = minute; parts.second = second
        guard let moment = calendar.date(from: parts) else { return nil }
        return Span(start: moment, end: moment, hasTime: true)
    }
}

extension Calendar {
    /// "Wed 2026-10-29 15:00" in this calendar's time zone and locale weekday names.
    package func compact(_ date: Date, time: Bool = true) -> String {
        let c = dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: date)
        let day = String(format: "%@ %04d-%02d-%02d", shortWeekdaySymbols[(c.weekday ?? 1) - 1], c.year ?? 0, c.month ?? 0, c.day ?? 0)
        return time ? day + String(format: " %02d:%02d", c.hour ?? 0, c.minute ?? 0) : day
    }
}
