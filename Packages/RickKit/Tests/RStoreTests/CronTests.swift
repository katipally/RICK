import Foundation
import Testing
@testable import RStore

private let utc = TimeZone(identifier: "UTC")!
private let newYork = TimeZone(identifier: "America/New_York")!
private func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

@Test func cronNamesAndStepsReadTheSameAsNumbers() throws {
    #expect(try CronExpression("*/15  9-17 * JAN-MAR Mon-Fri").text == "*/15 9-17 * jan-mar mon-fri")
    let named = try CronExpression("0 8 * * mon-fri"), numbered = try CronExpression("0 8 * * 1-5")
    let after = date("2026-11-27T12:00:00Z")
    #expect(named.next(after: after, in: utc) == numbered.next(after: after, in: utc))
}

@Test func cronRefusesWhatCannotRun() {
    for bad in ["", "* * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "* * * * 8", "5-1 * * * *", "*/0 * * * *", "a * * * *", "0 0 30 2 *", "0 0 31 4 *"] {
        #expect(throws: RoutineError.self, "\(bad)") { _ = try CronExpression(bad) }
    }
}

@Test func cronWeekdaysSkipTheWeekend() throws {
    let cron = try CronExpression("30 8 * * 1-5")
    #expect(cron.next(after: date("2026-11-27T12:00:00Z"), in: utc) == date("2026-11-30T08:30:00Z"))
    #expect(cron.next(after: date("2026-11-30T08:30:00Z"), in: utc) == date("2026-12-01T08:30:00Z"))
}

@Test func cronWithBothDayFieldsRunsOnEitherMatch() throws {
    let cron = try CronExpression("0 0 13 * 5")
    #expect(cron.next(after: date("2026-11-01T00:00:00Z"), in: utc) == date("2026-11-06T00:00:00Z"))
    #expect(cron.next(after: date("2026-11-06T00:00:00Z"), in: utc) == date("2026-11-13T00:00:00Z"))
}

@Test func cronSundayIsZeroOrSeven() throws {
    let after = date("2026-11-27T12:00:00Z")
    #expect(try CronExpression("0 9 * * 0").next(after: after, in: utc) == CronExpression("0 9 * * 7").next(after: after, in: utc))
    #expect(try CronExpression("0 9 * * 7").next(after: after, in: utc) == date("2026-11-29T09:00:00Z"))
}

@Test func cronLeapDayWaitsForTheNextLeapYear() throws {
    #expect(try CronExpression("0 0 29 2 *").next(after: date("2026-03-01T00:00:00Z"), in: utc) == date("2028-02-29T00:00:00Z"))
}

@Test func cronSkipsTheHourThatDoesNotExistAndTakesTheFirstOfARepeatedOne() throws {
    let spring = try CronExpression("30 2 * * *").next(after: date("2026-03-08T05:00:00Z"), in: newYork)
    #expect(spring.map { $0 >= date("2026-03-08T07:00:00Z") && $0 <= date("2026-03-08T08:00:00Z") } == true)
    #expect(try CronExpression("30 1 * * *").next(after: date("2026-11-01T04:00:00Z"), in: newYork) == date("2026-11-01T05:30:00Z"))
}

@Test func cronIsStrictlyAfterAndSurvivesCoding() throws {
    let cron = try CronExpression("0 * * * *")
    #expect(cron.next(after: date("2026-11-02T10:00:00Z"), in: utc) == date("2026-11-02T11:00:00Z"))
    let schedule = RoutineSchedule.cron(cron)
    let data = try JSONEncoder().encode(schedule)
    #expect(try JSONDecoder().decode(RoutineSchedule.self, from: data) == schedule)
    #expect(String(decoding: data, as: UTF8.self).contains("0 * * * *"))
}

@Test func scheduleTextReadsBackAsTheSameSchedule() throws {
    let schedules: [RoutineSchedule] = [.every(seconds: 1_800), .every(seconds: 7_200), .daily(hour: 8, minute: 0, weekdays: []), .daily(hour: 17, minute: 30, weekdays: [2, 4, 6]),
                                        .cron(try CronExpression("*/15 9-17 * * 1-5")), .once(date("2027-01-05T09:00:00Z"))]
    for schedule in schedules { #expect(try RoutineSchedule.parse(schedule.text(in: utc), zone: utc) == schedule, "\(schedule.text(in: utc))") }
    #expect(throws: RoutineError.self) { _ = try RoutineSchedule.parse("sometimes") }
}

@Test func aSilentReplyCostsNoNotice() {
    #expect(RoutineOptions.isSilent("ROUTINE_OK"))
    #expect(RoutineOptions.isSilent("Checked the inbox. ROUTINE_OK"))
    #expect(RoutineOptions.isSilent("HEARTBEAT_OK"))
    #expect(!RoutineOptions.isSilent("ROUTINE_OK " + String(repeating: "long ", count: 200)))
    #expect(!RoutineOptions.isSilent("Three new messages."))
}
