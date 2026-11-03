import Foundation

/// Calendar days and wall-clock times as cards write them. Plain arithmetic on the proleptic Gregorian calendar in UTC, so no time zone or daylight saving shift can move a day.
public enum WidgetDates {
    public struct Day: Hashable, Comparable, Sendable {
        public let year: Int, month: Int, day: Int
        /// Days since 1970-01-01.
        public let ordinal: Int

        /// Exactly `YYYY-MM-DD`, a real day, in 2000 to 2100. A time zone never belongs to a day.
        public init?(_ text: String) {
            let bytes = Array(text.utf8)
            guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
                  let year = Self.digits(bytes, 0, 4), let month = Self.digits(bytes, 5, 2), let day = Self.digits(bytes, 8, 2),
                  (2000...2100).contains(year), (1...12).contains(month), (1...Self.length(of: month, in: year)).contains(day) else { return nil }
            self.year = year; self.month = month; self.day = day
            ordinal = Self.ordinal(year, month, day)
        }

        public init(ordinal: Int) {
            let z = ordinal + 719_468, era = (z >= 0 ? z : z - 146_096) / 146_097, doe = z - era * 146_097
            let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
            let month = mp < 10 ? mp + 3 : mp - 9
            self.ordinal = ordinal
            self.day = doy - (153 * mp + 2) / 5 + 1
            self.month = month
            self.year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        }

        public var text: String { String(format: "%04d-%02d-%02d", year, month, day) }
        /// 0 is Sunday.
        public var weekday: Int { ((ordinal + 4) % 7 + 7) % 7 }
        public func adding(days: Int) -> Day { Day(ordinal: ordinal + days) }
        public static func < (a: Day, b: Day) -> Bool { a.ordinal < b.ordinal }
        /// Days from `self` to `other`, counting both ends.
        public func span(to other: Day) -> Int { other.ordinal - ordinal + 1 }

        static func digits(_ bytes: [UInt8], _ start: Int, _ count: Int) -> Int? {
            var value = 0
            for byte in bytes[start..<start + count] {
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }

        private static func length(of month: Int, in year: Int) -> Int {
            switch month {
            case 2: year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
        }

        private static func ordinal(_ year: Int, _ month: Int, _ day: Int) -> Int {
            let y = month <= 2 ? year - 1 : year, era = y / 400, yoe = y - era * 400
            let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
            return era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        }
    }

    /// `YYYY-MM-DDTHH:mm[:ss]` with an optional `Z` or `+HH:mm`. With an offset it names an instant; without one it is wall-clock time as written.
    public struct Moment: Hashable, Sendable {
        public let day: Day
        public let hour: Int, minute: Int, second: Int
        /// Seconds east of UTC, or nil for a time with no zone.
        public let offset: Int?

        public init?(_ text: String) {
            let bytes = Array(text.utf8)
            guard bytes.count >= 16, bytes[10] == 84, bytes[13] == 58, let day = Day(String(decoding: bytes[0..<10], as: UTF8.self)),
                  let hour = Day.digits(bytes, 11, 2), let minute = Day.digits(bytes, 14, 2), hour < 24, minute < 60 else { return nil }
            var at = 16, second = 0
            if bytes.count >= 19, bytes[16] == 58 {
                guard let value = Day.digits(bytes, 17, 2), value < 60 else { return nil }
                second = value; at = 19
            }
            var offset: Int?
            switch bytes.count - at {
            case 0: break
            case 1 where bytes[at] == 90: offset = 0
            case 6 where bytes[at] == 43 || bytes[at] == 45:
                guard bytes[at + 3] == 58, let hours = Day.digits(bytes, at + 1, 2), let minutes = Day.digits(bytes, at + 4, 2), hours < 24, minutes < 60 else { return nil }
                offset = (hours * 3_600 + minutes * 60) * (bytes[at] == 45 ? -1 : 1)
            default: return nil
            }
            self.day = day; self.hour = hour; self.minute = minute; self.second = second; self.offset = offset
        }

        /// Orders moments by the instant they name, a time with no zone as if it were UTC.
        public var key: Int { day.ordinal * 86_400 + hour * 3_600 + minute * 60 + second - (offset ?? 0) }
        public var instant: Date? { offset == nil ? nil : Date(timeIntervalSince1970: TimeInterval(key)) }
    }

    /// An instant as `YYYY-MM-DDTHH:mm:ssZ`, the form a timer's deadline is stored in.
    public static func string(from date: Date) -> String {
        let seconds = Int(date.timeIntervalSince1970.rounded(.down)), days = Int((Double(seconds) / 86_400).rounded(.down)), rest = seconds - days * 86_400
        return Day(ordinal: days).text + String(format: "T%02d:%02d:%02dZ", rest / 3_600, rest % 3_600 / 60, rest % 60)
    }
}
