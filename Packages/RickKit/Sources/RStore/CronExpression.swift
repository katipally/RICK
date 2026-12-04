import Foundation

/// Five-field cron: minute hour day-of-month month day-of-week. Fields take `*`, lists, ranges, steps (`*/15`, `10-50/10`) and names (`jan`, `mon-fri`); day-of-week 0 and 7 are Sunday.
/// When both day fields are restricted a day matching either one runs (the Vixie rule). It reads and writes as its source text, which is what the routine file and the stored schedule hold.
public struct CronExpression: Codable, Sendable, Equatable {
    public let text: String
    private let minutes: UInt64, hours: UInt64, days: UInt64, months: UInt64, weekdays: UInt64
    private let anyDay: Bool, anyWeekday: Bool

    /// A leap-day expression waits at most 8 years between runs, 2,922 days.
    static let horizonDays = 2_922
    private static let allMonths: UInt64 = 0x1FFE, allDays: UInt64 = 0xFFFF_FFFE, allWeekdays: UInt64 = 0x7F
    private static let monthNames = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    private static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    private static let monthLengths = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    public init(_ text: String) throws {
        let fields = text.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard fields.count == 5 else { throw RoutineError("Cron takes five fields: minute hour day-of-month month day-of-week, such as `30 8 * * 1-5`.") }
        let canonical = fields.joined(separator: " ")
        let (minutes, hours, days) = (try Self.mask(fields[0], 0...59, label: "minute"), try Self.mask(fields[1], 0...23, label: "hour"), try Self.mask(fields[2], 1...31, label: "day of month"))
        let months = try Self.mask(fields[3], 1...12, names: Self.monthNames, first: 1, label: "month")
        let raw = try Self.mask(fields[4], 0...7, names: Self.weekdayNames, first: 0, label: "day of week")
        let (starDay, starWeekday) = (fields[2].hasPrefix("*"), fields[4].hasPrefix("*"))
        if !starDay, starWeekday, !Self.monthLengths.indices.contains(where: { months >> UInt64($0 + 1) & 1 == 1 && days & ((1 << UInt64(Self.monthLengths[$0] + 1)) - 2) != 0 }) {
            throw RoutineError("Cron `\(canonical)` never runs: no month has that day.")
        }
        self.text = canonical
        self.minutes = minutes; self.hours = hours; self.days = days; self.months = months
        self.weekdays = (raw | raw >> 7) & Self.allWeekdays
        self.anyDay = starDay; self.anyWeekday = starWeekday
    }

    public init(from decoder: any Decoder) throws { try self.init(decoder.singleValueContainer().decode(String.self)) }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }

    private static func mask(_ field: String, _ range: ClosedRange<Int>, names: [String] = [], first: Int = 0, label: String) throws -> UInt64 {
        func bad() -> RoutineError { RoutineError("Cron \(label) `\(field)` takes \(range.lowerBound) to \(range.upperBound)\(names.isEmpty ? "" : " or a name"), with lists, ranges and steps.") }
        func number(_ word: Substring) throws -> Int {
            if let value = Int(word) { return value }
            guard let index = names.firstIndex(of: String(word.prefix(3))), word.count >= 3 else { throw bad() }
            return index + first
        }
        var result: UInt64 = 0
        for part in field.split(separator: ",", omittingEmptySubsequences: false) {
            let sides = part.split(separator: "/", omittingEmptySubsequences: false)
            guard sides.count <= 2, let step = sides.count == 2 ? Int(sides[1]) : 1, step >= 1 else { throw bad() }
            let ends = sides[0].split(separator: "-", omittingEmptySubsequences: false)
            let (low, high): (Int, Int)
            switch ends.count {
            case 1 where ends[0] == "*": (low, high) = (range.lowerBound, range.upperBound)
            case 1: low = try number(ends[0]); high = sides.count == 2 ? range.upperBound : low
            case 2: (low, high) = (try number(ends[0]), try number(ends[1]))
            default: throw bad()
            }
            guard low <= high, range.contains(low), range.contains(high) else { throw bad() }
            for value in stride(from: low, through: high, by: step) { result |= 1 << UInt64(value) }
        }
        return result
    }

    /// The first run strictly after `after`, nil when none comes within 8 years. Whole days are skipped from the month and day masks, then the hour and minute come from their masks.
    /// A time that does not exist on a daylight-saving day runs at the next valid time, and one that happens twice at the first. O(D) for the D days scanned, at most 2,922, and O(1) for an ordinary expression.
    public func next(after: Date, in zone: TimeZone) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var day = calendar.startOfDay(for: after)
        let now = calendar.dateComponents([.hour, .minute], from: after)
        for offset in 0..<Self.horizonDays {
            if offset > 0 {
                guard let following = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
                day = following
            }
            let parts = calendar.dateComponents([.month, .day, .weekday], from: day)
            guard months >> UInt64(parts.month!) & 1 == 1, matches(day: parts.day!, weekday: parts.weekday! - 1) else { continue }
            let (startHour, startMinute) = offset == 0 ? (now.hour!, now.minute!) : (0, 0)
            for hour in startHour..<24 where hours >> UInt64(hour) & 1 == 1 {
                for minute in (hour == startHour ? startMinute : 0)..<60 where minutes >> UInt64(minute) & 1 == 1 {
                    if let at = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day, matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward), at > after { return at }
                }
            }
        }
        return nil
    }

    private func matches(day: Int, weekday: Int) -> Bool {
        let ofMonth = days >> UInt64(day) & 1 == 1, ofWeek = weekdays >> UInt64(weekday) & 1 == 1
        return anyDay || anyWeekday ? ofMonth && ofWeek : ofMonth || ofWeek
    }

    /// The same schedule as a daily one when it is a single time on some or all days of the week, so it reads in the same words.
    var dailyShape: RoutineSchedule? {
        guard minutes.nonzeroBitCount == 1, hours.nonzeroBitCount == 1, days == Self.allDays, months == Self.allMonths else { return nil }
        let listed = weekdays == Self.allWeekdays ? [] : (0..<7).filter { weekdays >> UInt64($0) & 1 == 1 }.map { $0 + 1 }
        return .daily(hour: hours.trailingZeroBitCount, minute: minutes.trailingZeroBitCount, weekdays: listed)
    }
}
