import Foundation
import Testing
@testable import RStore

private let newYork = TimeZone(identifier: "America/New_York")!
private let berlin = TimeZone(identifier: "Europe/Berlin")!
private let utc = TimeZone(identifier: "UTC")!

private func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

private func clock(_ date: Date, in zone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(format: "%04d-%02d-%02d %02d:%02d", parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!)
}

@Test func aDailyTimeFiresInItsOwnZoneOnItsOwnDays() {
    let weekdays = RoutineSchedule.daily(hour: 8, minute: 0, weekdays: [2, 3, 4, 5, 6])
    // Friday 2026-10-30 09:00 in Berlin: the next weekday 8:00 is Monday.
    let friday = date("2026-10-30T09:00:00+01:00")
    #expect(clock(weekdays.next(after: friday, in: berlin)!, in: berlin) == "2026-11-02 08:00")
    // The same instant is still Friday morning in New York, so it fires that day.
    #expect(clock(weekdays.next(after: date("2026-10-30T11:00:00Z"), in: newYork)!, in: newYork) == "2026-10-30 08:00")
    #expect(clock(weekdays.next(after: date("2026-10-30T11:00:00Z"), in: utc)!, in: utc) == "2026-11-02 08:00")
    #expect(clock(weekdays.next(after: date("2026-10-29T11:00:00Z"), in: utc)!, in: utc) == "2026-10-30 08:00")
    // Strictly after: the exact time itself is not due again.
    #expect(clock(weekdays.next(after: date("2026-10-30T08:00:00Z"), in: utc)!, in: utc) == "2026-11-02 08:00")
}

@Test func theClockTimeHoldsAcrossDaylightSavingAndTheInstantMoves() {
    let daily = RoutineSchedule.daily(hour: 8, minute: 0, weekdays: [])
    let before = daily.next(after: date("2026-10-31T00:00:00-04:00"), in: newYork)!, after = daily.next(after: before, in: newYork)!
    #expect(clock(before, in: newYork) == "2026-10-31 08:00" && clock(after, in: newYork) == "2026-11-01 08:00")
    #expect(after.timeIntervalSince(before) == 25 * 3600, "the fall-back day is 25 hours long")
}

@Test func aTimeThatHappensTwiceFiresOnceAndATimeThatNeverHappensFiresAtTheNextValidTime() {
    let repeated = RoutineSchedule.daily(hour: 1, minute: 30, weekdays: [])
    var at = date("2026-10-31T12:00:00-04:00")
    var seen: [String] = []
    for _ in 0..<3 { at = repeated.next(after: at, in: newYork)!; seen.append(clock(at, in: newYork)) }
    #expect(seen == ["2026-11-01 01:30", "2026-11-02 01:30", "2026-11-03 01:30"])
    #expect(at.timeIntervalSince(repeated.next(after: date("2026-10-31T12:00:00-04:00"), in: newYork)!) == 49 * 3600, "two days of the clock time, one of them the 25-hour day")

    let missing = RoutineSchedule.daily(hour: 2, minute: 30, weekdays: [])
    var gap = date("2026-03-07T12:00:00-05:00")
    seen = []
    for _ in 0..<3 { gap = missing.next(after: gap, in: newYork)!; seen.append(clock(gap, in: newYork)) }
    #expect(seen == ["2026-03-08 03:00", "2026-03-09 02:30", "2026-03-10 02:30"])
}

@Test func intervalsAndOneOffTimes() {
    let start = date("2026-11-01T10:00:00Z")
    #expect(RoutineSchedule.every(seconds: 1800).next(after: start, in: utc) == start.addingTimeInterval(1800))
    let once = RoutineSchedule.once(start.addingTimeInterval(60))
    #expect(once.next(after: start, in: utc) == start.addingTimeInterval(60))
    #expect(once.next(after: start.addingTimeInterval(60), in: utc) == nil)
    #expect(once.next(after: start.addingTimeInterval(9999), in: utc) == nil)
}

@Test func invalidSchedulesAreRefused() {
    for bad in [RoutineSchedule.every(seconds: 59), .every(seconds: 0), .every(seconds: -5), .every(seconds: RoutineSchedule.maximumInterval + 1),
                .daily(hour: 24, minute: 0, weekdays: []), .daily(hour: 8, minute: 60, weekdays: []), .daily(hour: 8, minute: 0, weekdays: [0]), .daily(hour: -1, minute: 0, weekdays: [8])] {
        #expect(throws: RoutineError.self) { try bad.validate() }
    }
    #expect(throws: Never.self) { try RoutineSchedule.every(seconds: 60).validate() }
}

@Test func commandLineTextBecomesSchedules() throws {
    #expect(try RoutineSchedule.interval("30m") == .every(seconds: 1800))
    #expect(try RoutineSchedule.interval("2h") == .every(seconds: 7200))
    #expect(try RoutineSchedule.interval("1d") == .every(seconds: 86400))
    #expect(try RoutineSchedule.interval("90") == .every(seconds: 90))
    for bad in ["", "m", "0m", "-5m", "abc", "10s", "1.5h", "9223372036854775807d"] { #expect(throws: RoutineError.self) { try RoutineSchedule.interval(bad) } }
    #expect(try RoutineSchedule.daily(at: "08:00", days: "weekdays") == .daily(hour: 8, minute: 0, weekdays: [2, 3, 4, 5, 6]))
    #expect(try RoutineSchedule.daily(at: "17:30", days: "fri") == .daily(hour: 17, minute: 30, weekdays: [6]))
    #expect(try RoutineSchedule.daily(at: "9:05", days: "Mon,wed,FRI") == .daily(hour: 9, minute: 5, weekdays: [2, 4, 6]))
    #expect(try RoutineSchedule.daily(at: "06:00", days: nil) == .daily(hour: 6, minute: 0, weekdays: []))
    #expect(try RoutineSchedule.daily(at: "06:00", days: "weekends") == .daily(hour: 6, minute: 0, weekdays: [1, 7]))
    for (time, days) in [("8", nil), ("25:00", nil), ("08:61", nil), ("08:00:00", nil), ("08:00", "someday"), ("08:00", "mo")] as [(String, String?)] {
        #expect(throws: RoutineError.self) { try RoutineSchedule.daily(at: time, days: days) }
    }
}

@Test func summariesSayWhenInPlainWords() {
    let english = Locale(identifier: "en_US")
    #expect(RoutineSchedule.every(seconds: 3600).summary(in: utc, locale: english) == "Every hour")
    #expect(RoutineSchedule.every(seconds: 1800).summary(in: utc, locale: english) == "Every 30 minutes")
    #expect(RoutineSchedule.every(seconds: 90).summary(in: utc, locale: english) == "Every 90 seconds")
    let weekdays = RoutineSchedule.daily(hour: 8, minute: 0, weekdays: [2, 3, 4, 5, 6]).summary(in: utc, locale: english)
    #expect(weekdays.hasPrefix("Weekdays at 8:00") && weekdays.hasSuffix("AM"))
    #expect(RoutineSchedule.daily(hour: 17, minute: 0, weekdays: [6]).summary(in: utc, locale: english).hasPrefix("Fridays at 5:00"))
    #expect(RoutineSchedule.daily(hour: 17, minute: 0, weekdays: [2, 4]).summary(in: utc, locale: english).hasPrefix("Mon, Wed at"))
    #expect(RoutineSchedule.daily(hour: 17, minute: 0, weekdays: []).summary(in: utc, locale: english).hasPrefix("Every day at"))
}

@Test func aScheduleSurvivesEncodingExactly() throws {
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    encoder.dateEncodingStrategy = .iso8601; decoder.dateDecodingStrategy = .iso8601
    for schedule in [RoutineSchedule.every(seconds: 600), .daily(hour: 8, minute: 15, weekdays: [2, 6]), .once(date("2026-12-24T09:00:00Z"))] {
        #expect(try decoder.decode(RoutineSchedule.self, from: encoder.encode(schedule)) == schedule)
    }
}

@Test func anIntervalCountsFromTheSlotItWasDueAtSoItsTimesStayOnOneGridHoweverLateEachRunIs() {
    let slot = date("2026-11-02T08:00:00Z"), hourly = RoutineSchedule.every(seconds: 3600)
    #expect(hourly.next(after: slot, slot: slot, in: utc) == date("2026-11-02T09:00:00Z"))
    #expect(hourly.next(after: date("2026-11-02T08:00:37Z"), slot: slot, in: utc) == date("2026-11-02T09:00:00Z"), "a run 37 seconds late does not push the next one back")
    #expect(hourly.next(after: date("2026-11-04T08:20:00Z"), slot: slot, in: utc) == date("2026-11-04T09:00:00Z"), "times missed while asleep are skipped, not made up")
    #expect(hourly.next(after: date("2026-11-04T09:00:00Z"), slot: slot, in: utc) == date("2026-11-04T10:00:00Z"), "strictly after")
    let grid = date("2026-11-02T08:00:00.753Z"), point = grid.addingTimeInterval(86_400 * 30)
    #expect(RoutineSchedule.every(seconds: 600).next(after: point.addingTimeInterval(-0.0004), slot: grid, in: utc) == point.addingTimeInterval(600), "a time under a millisecond ahead reads back as already due, so it is not offered")
    #expect(hourly.next(after: date("2026-11-02T07:20:00Z"), slot: slot, in: utc) == date("2026-11-02T08:00:00Z"), "the grid reaches back, as after a clock set back")
    #expect(hourly.next(after: date("2026-11-02T08:20:00Z"), in: utc) == date("2026-11-02T09:20:00Z"), "with no slot it counts from now")
    var at = slot
    for _ in 0..<200 {
        at = at.addingTimeInterval(3600 + 41)
        let next = try! #require(hourly.next(after: at, slot: slot, in: utc))
        #expect(next > at && next.timeIntervalSince(slot).truncatingRemainder(dividingBy: 3600) == 0)
    }
}
