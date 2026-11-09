import Foundation
import Testing
@testable import RHome

private func calendar(_ zone: String = "UTC") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func utc(_ iso: String) -> Date { try! Date(iso, strategy: .iso8601) }

/// 2026-11-04 is a Wednesday and 2026-11-06 a Friday.
private func resolve(_ text: String, from now: String, zone: String = "UTC") -> String? {
    PromiseTime.when(in: text, now: utc(now), calendar: calendar(zone)).map { $0.formatted(.iso8601) }
}

@Suite struct PromiseTimeTests {
    @Test func aWeekdayIsTenInTheMorningAndNeverTheMomentThatAlreadyPassed() {
        #expect(resolve("I'll send it by Friday", from: "2026-11-04T14:00:00Z") == "2026-11-06T10:00:00Z")
        #expect(resolve("by friday", from: "2026-11-06T09:00:00Z") == "2026-11-06T10:00:00Z", "still ahead today")
        #expect(resolve("by friday", from: "2026-11-06T11:00:00Z") == "2026-11-13T10:00:00Z", "past today, so next week")
        #expect(resolve("on Wed", from: "2026-11-04T14:00:00Z") == "2026-11-11T10:00:00Z")
    }

    @Test func theWeekWrapsOverTheWeekend() {
        #expect(resolve("monday", from: "2026-11-07T12:00:00Z") == "2026-11-09T10:00:00Z")
        #expect(resolve("sunday", from: "2026-11-07T12:00:00Z") == "2026-11-08T10:00:00Z")
        #expect(resolve("this weekend", from: "2026-11-04T08:00:00Z") == "2026-11-07T10:00:00Z")
        #expect(resolve("next week", from: "2026-11-07T08:00:00Z") == "2026-11-09T09:00:00Z")
        #expect(resolve("by end of week", from: "2026-11-04T08:00:00Z") == "2026-11-06T17:00:00Z")
    }

    @Test func nextFridayIsTheFirstOneAfterToday() {
        #expect(resolve("next friday", from: "2026-11-04T14:00:00Z") == "2026-11-06T10:00:00Z")
        #expect(resolve("next friday", from: "2026-11-06T08:00:00Z") == "2026-11-13T10:00:00Z", "not today")
    }

    @Test func tomorrowIsNineAndAPartOfTheDayOrAClockTimeReplacesTheDefault() {
        #expect(resolve("tomorrow", from: "2026-11-04T14:00:00Z") == "2026-11-05T09:00:00Z")
        #expect(resolve("tomorrow afternoon", from: "2026-11-04T14:00:00Z") == "2026-11-05T14:00:00Z")
        #expect(resolve("Tomorrow at 3pm", from: "2026-11-04T14:00:00Z") == "2026-11-05T15:00:00Z")
        #expect(resolve("friday at 2:30 p.m.", from: "2026-11-04T14:00:00Z") == "2026-11-06T14:30:00Z")
        #expect(resolve("monday at 08:15", from: "2026-11-04T14:00:00Z") == "2026-11-09T08:15:00Z")
    }

    @Test func endOfDayIsFiveAndRollsToTomorrowOnceItIsPast() {
        #expect(resolve("by end of day", from: "2026-11-04T14:00:00Z") == "2026-11-04T17:00:00Z")
        #expect(resolve("EOD", from: "2026-11-04T18:00:00Z") == "2026-11-05T17:00:00Z")
        #expect(resolve("today", from: "2026-11-04T09:00:00Z") == "2026-11-04T17:00:00Z")
    }

    @Test func aClockTimeAloneRollsForward() {
        #expect(resolve("at 9am", from: "2026-11-04T14:00:00Z") == "2026-11-05T09:00:00Z", "past today")
        #expect(resolve("at 5pm", from: "2026-11-04T14:00:00Z") == "2026-11-04T17:00:00Z")
        #expect(resolve("tonight", from: "2026-11-04T14:00:00Z") == "2026-11-04T19:00:00Z")
        #expect(resolve("noon", from: "2026-11-04T14:00:00Z") == "2026-11-05T12:00:00Z")
    }

    @Test func relativeTimesAndDates() {
        #expect(resolve("in 2 hours", from: "2026-11-04T14:00:00Z") == "2026-11-04T16:00:00Z")
        #expect(resolve("in 30 minutes", from: "2026-11-04T14:00:00Z") == "2026-11-04T14:30:00Z")
        #expect(resolve("in 3 days", from: "2026-11-04T14:00:00Z") == "2026-11-07T10:00:00Z")
        #expect(resolve("due 2026-11-20", from: "2026-11-04T14:00:00Z") == "2026-11-20T10:00:00Z")
        #expect(resolve("due 2026-11-01", from: "2026-11-04T14:00:00Z") == nil, "a date already past is stale")
        #expect(resolve("by Nov 20th", from: "2026-11-04T14:00:00Z") == "2026-11-20T10:00:00Z")
        #expect(resolve("5 January", from: "2026-11-04T14:00:00Z") == "2027-01-05T10:00:00Z", "the next one, a year on")
    }

    @Test func textWithNoTimeGivesNothing() {
        #expect(resolve("I'll send the deck to Sam", from: "2026-11-04T14:00:00Z") == nil)
        #expect(resolve("the sun was bright and the money sat there", from: "2026-11-04T14:00:00Z") == nil)
        #expect(resolve("", from: "2026-11-04T14:00:00Z") == nil)
    }

    @Test func daylightSavingKeepsTheWallClockTime() {
        // US clocks went forward on 2026-03-08 and back on 2026-11-01.
        #expect(resolve("tomorrow", from: "2026-03-08T01:00:00Z", zone: "America/New_York") == "2026-03-08T13:00:00Z", "Sat evening to Sun 9:00 EDT")
        #expect(resolve("tomorrow", from: "2026-11-01T01:00:00Z", zone: "America/New_York") == "2026-11-01T14:00:00Z", "Sun 9:00 EST after the clocks went back")
        #expect(resolve("monday", from: "2026-03-07T20:00:00Z", zone: "America/New_York") == "2026-03-09T14:00:00Z", "10:00 EDT")
        #expect(resolve("tomorrow at 2:30am", from: "2026-03-07T20:00:00Z", zone: "America/New_York") == "2026-03-08T07:00:00Z", "the hour that does not exist moves to 3:00 EDT")
    }

    @Test func aDueDayBecomesTenOrFiveOrNothingOnceOver() {
        let zone = calendar()
        let day = utc("2026-11-06T00:00:00Z")
        #expect(PromiseTime.moment(on: day, now: utc("2026-11-04T14:00:00Z"), calendar: zone) == utc("2026-11-06T10:00:00Z"))
        #expect(PromiseTime.moment(on: day, now: utc("2026-11-06T12:00:00Z"), calendar: zone) == utc("2026-11-06T17:00:00Z"))
        #expect(PromiseTime.moment(on: day, now: utc("2026-11-06T18:00:00Z"), calendar: zone) == nil)
    }
}
