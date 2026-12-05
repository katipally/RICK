import Foundation
import Testing
@testable import RStore

private let berlin = TimeZone(identifier: "Europe/Berlin")!
private func at(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

struct CadenceTests {
    @Test func aDailyTimeThatDoesNotExistOnTheSpringForwardDayFiresAtTheNextValidTime() {
        let cadence = Cadence.daily(hour: 2, minute: 30, weekdays: [])
        #expect(cadence.next(after: at("2026-03-28T12:00:00Z"), in: berlin) == at("2026-03-29T01:00:00Z"), "02:30 is skipped, so 03:00 local")
    }

    @Test func aDailyTimeThatHappensTwiceOnTheFallBackDayFiresAtTheFirst() {
        let cadence = Cadence.daily(hour: 2, minute: 30, weekdays: [])
        #expect(cadence.next(after: at("2026-10-24T12:00:00Z"), in: berlin) == at("2026-10-25T00:30:00Z"), "02:30 summer time comes first")
    }

    @Test func weekdaysSkipTheWeekend() {
        let cadence = Cadence.daily(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])
        #expect(cadence.next(after: at("2026-12-04T10:00:00Z"), in: berlin) == at("2026-12-07T08:00:00Z"), "after Friday's time it is Monday")
        #expect(Cadence.daily(hour: 9, minute: 0, weekdays: [1]).next(after: at("2026-12-04T10:00:00Z"), in: berlin) == at("2026-12-06T08:00:00Z"))
    }

    @Test func anIntervalStaysOnItsGridAndSkipsWhatWasMissed() {
        let cadence = Cadence.every(seconds: 3600)
        #expect(cadence.next(after: at("2026-12-04T12:20:00Z"), slot: at("2026-12-04T10:00:00Z"), in: berlin) == at("2026-12-04T13:00:00Z"))
        #expect(cadence.next(after: at("2026-12-04T12:20:00Z"), in: berlin) == at("2026-12-04T13:20:00Z"), "with no slot it counts from now")
    }

    @Test func onceFiresOnlyIfStillAhead() {
        #expect(Cadence.once(at("2026-12-05T09:00:00Z")).next(after: at("2026-12-04T09:00:00Z"), in: berlin) == at("2026-12-05T09:00:00Z"))
        #expect(Cadence.once(at("2026-12-03T09:00:00Z")).next(after: at("2026-12-04T09:00:00Z"), in: berlin) == nil)
        #expect(!Cadence.once(.now).repeats && Cadence.every(seconds: 60).repeats)
    }

    @Test func wordsBecomeACadenceAndAnythingElseIsAPlainError() throws {
        let when = at("2026-12-04T08:30:00Z")
        #expect(try Cadence.fromWords("every 2h", at: when, zone: berlin) == .every(seconds: 7200))
        #expect(try Cadence.fromWords("every 30 minutes", at: when, zone: berlin) == .every(seconds: 1800))
        #expect(try Cadence.fromWords("daily", at: when, zone: berlin) == .daily(hour: 9, minute: 30, weekdays: []))
        #expect(try Cadence.fromWords("weekdays", at: when, zone: berlin) == .daily(hour: 9, minute: 30, weekdays: [2, 3, 4, 5, 6]))
        #expect(try Cadence.fromWords("weekly", at: when, zone: berlin) == .daily(hour: 9, minute: 30, weekdays: [6]))
        #expect(try Cadence.fromWords("mon,wed,fri", at: when, zone: berlin) == .daily(hour: 9, minute: 30, weekdays: [2, 4, 6]))
        #expect(throws: AgendaError.self) { try Cadence.fromWords("sometimes", at: when, zone: berlin) }
        #expect(throws: AgendaError.self) { try Cadence.fromWords("every 10 seconds", at: when, zone: berlin) }
    }

    @Test func validationBoundsIntervalsAndClockTimes() {
        #expect(throws: AgendaError.self) { try Cadence.every(seconds: 30).validate() }
        #expect(throws: AgendaError.self) { try Cadence.every(seconds: 400 * 86_400).validate() }
        #expect(throws: AgendaError.self) { try Cadence.daily(hour: 24, minute: 0, weekdays: []).validate() }
        #expect(throws: AgendaError.self) { try Cadence.daily(hour: 9, minute: 0, weekdays: [8]).validate() }
        #expect(throws: Never.self) { try Cadence.every(seconds: Cadence.minimumWatchInterval).validate() }
    }
}
