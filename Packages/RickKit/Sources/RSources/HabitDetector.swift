import Foundation

/// A site that opens at about the same time on most weekdays.
public struct Habit: Sendable, Equatable {
    /// Stable across detections, such as `site:github.com`.
    public var key: String
    public var label: String
    /// Minutes after midnight, the middle of the cluster.
    public var minute: Int
    /// Weekdays in the cluster, out of `of` weekdays looked at.
    public var days: Int
    public var of: Int
}

extension Habit {
    /// "most weekdays around 9 AM".
    public func sentence(calendar: Calendar = .autoupdatingCurrent) -> String { HabitDetector.sentence(self, calendar: calendar) }
}

/// One first use of a site on one day.
struct Use: Sendable, Equatable {
    var key: String
    var label: String
    var at: Date
}

enum HabitDetector {
    /// The last this many weekdays are looked at, today included.
    static let lookback = 10
    /// A habit needs the same thing on at least this many of them.
    static let minimumDays = 3
    /// Those days' first uses must fall within this many minutes of each other.
    static let window = 60

    /// The habits in `uses`, most days first. Each key keeps its earliest use per weekday, and a two-pointer sweep over those times finds the widest group that fits in `window`.
    /// O(U + K d log d) for U uses over K keys and at most `lookback` days each.
    static func detect(_ uses: [Use], now: Date, calendar: Calendar) -> [Habit] {
        let days = weekdays(endingAt: now, calendar: calendar)
        let counted = Set(days)
        var firsts: [String: (label: String, byDay: [Date: Int])] = [:]
        for use in uses {
            let day = calendar.startOfDay(for: use.at)
            guard counted.contains(day) else { continue }
            let parts = calendar.dateComponents([.hour, .minute], from: use.at)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            var entry = firsts[use.key] ?? (use.label, [:])
            entry.byDay[day] = min(entry.byDay[day] ?? minute, minute)
            firsts[use.key] = entry
        }
        return firsts.compactMap { key, entry -> Habit? in
            let times = entry.byDay.values.sorted()
            guard times.count >= minimumDays else { return nil }
            var best = 0..<0, low = 0
            for high in times.indices {
                while times[high] - times[low] > window { low += 1 }
                if high + 1 - low > best.count { best = low..<high + 1 }
            }
            guard best.count >= minimumDays else { return nil }
            let cluster = times[best]
            return Habit(key: key, label: entry.label, minute: cluster[cluster.startIndex + cluster.count / 2], days: cluster.count, of: days.count)
        }.sorted { ($0.days, $1.key) > ($1.days, $0.key) }
    }

    /// Start of each of the last `lookback` Monday-to-Friday days, newest first. O(lookback).
    static func weekdays(endingAt now: Date, calendar: Calendar) -> [Date] {
        var found: [Date] = []
        var day = calendar.startOfDay(for: now)
        while found.count < lookback {
            if !calendar.isDateInWeekend(day) { found.append(day) }
            guard let earlier = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = earlier
        }
        return found
    }

    /// "Most weekdays around 9 AM", or "Most weekdays around 9:30 AM", by the nearest half hour.
    static func sentence(_ habit: Habit, calendar: Calendar) -> String {
        let half = (habit.minute + 15) / 30 * 30
        let time = calendar.date(bySettingHour: half / 60 % 24, minute: half % 60, second: 0, of: Date(timeIntervalSince1970: 0)) ?? .now
        let hour = Date.FormatStyle(timeZone: calendar.timeZone).hour()
        let clock = half % 60 == 0 ? time.formatted(hour) : time.formatted(hour.minute())
        return String(localized: "most weekdays around \(clock)")
    }
}
