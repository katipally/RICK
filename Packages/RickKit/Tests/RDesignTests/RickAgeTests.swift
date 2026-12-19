import Foundation
import RDesign
import Testing

@Suite struct RickAgeTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func age(_ seconds: TimeInterval) -> RickAge { RickAge(of: now.addingTimeInterval(-seconds), at: now) }
    private func next(_ seconds: TimeInterval) -> TimeInterval? { RickAge.nextChange(of: now.addingTimeInterval(-seconds), at: now) }

    @Test func aDateReadsByHowFarItIs() {
        #expect(age(0) == .now)
        #expect(age(59) == .now)
        #expect(age(60) == .relative)
        #expect(age(2 * 86_400 - 1) == .relative)
        #expect(age(2 * 86_400) == .weekday)
        #expect(age(7 * 86_400) == .date)
        #expect(age(365 * 86_400) == .distant)
    }

    @Test func aFutureDateReadsLikeAPastOne() {
        #expect(age(-30) == .now, "clock skew")
        #expect(age(-3_600) == .relative)
        #expect(age(-3 * 86_400) == .weekday)
        #expect(age(-400 * 86_400) == .distant)
    }

    @Test func oddDatesNeverCrash() {
        #expect(RickAge(of: .distantPast, at: now) == .distant)
        #expect(RickAge(of: .distantFuture, at: now) == .distant)
        #expect(RickAge(of: Date(timeIntervalSinceReferenceDate: .nan), at: now) == .distant)
        #expect(RickAge.nextChange(of: .distantPast, at: now) == nil)
        #expect(RickAge.nextChange(of: Date(timeIntervalSinceReferenceDate: .infinity), at: now) == nil)
        #expect(RickAge.nextChange(of: Date(timeIntervalSinceReferenceDate: .nan), at: now) == nil)
    }

    @Test func itWakesAtTheNextWholeUnit() throws {
        #expect(try #require(next(10)) == 50.05, "to the minute mark")
        #expect(try #require(next(90)) == 30.05)
        #expect(try #require(next(3_600 + 120)) == 3_480.05, "hours tick on the hour")
        #expect(try #require(next(86_400 + 3_600)) == 82_800.05, "days tick on the day")
    }

    @Test func itWakesWhenTheFormChanges() throws {
        #expect(try #require(next(2 * 86_400 + 100)) == 5 * 86_400 - 100 + 0.05, "weekday to date")
        #expect(try #require(next(2 * 86_400 - 10)) == 10.05, "relative to weekday")
    }

    @Test func aFixedDateNeverWakes() {
        #expect(next(400 * 86_400) == nil)
    }

    @Test func aFutureDateWakesAsItApproaches() throws {
        #expect(try #require(next(-90)) == 30.05, "the minute count drops")
        #expect(try #require(next(-30)) == 30.05, "reaches now")
    }
}
