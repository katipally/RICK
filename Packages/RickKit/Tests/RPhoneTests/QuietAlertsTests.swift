import Foundation
import RHome
import Testing
@testable import RPhone

struct QuietAlertsTests {
    private static let calendar = { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!; return calendar }()
    private static let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))

    private func at(_ hours: Double) -> Date { Self.midnight.addingTimeInterval(hours * 3_600) }

    private func hours(from start: Int = 22 * 60, to end: Int = 8 * 60, on: Bool = true) -> ProactiveSettings {
        var settings = ProactiveSettings()
        settings.quietHours = on
        settings.quietStartMinute = start
        settings.quietEndMinute = end
        return settings
    }

    private func release(_ raised: Date, startedAt: Date? = nil, _ settings: ProactiveSettings) -> Date? {
        QuietAlerts.releaseDate(raised: raised, startedAt: startedAt, settings: settings, calendar: Self.calendar)
    }

    @Test func aWindowCrossingMidnightReleasesAtTheNextMorning() {
        #expect(release(at(23), hours()) == at(32))
        #expect(release(at(3), hours()) == at(8))
    }

    @Test func aWindowInsideOneDayReleasesAtItsEnd() {
        #expect(release(at(7.75), hours(from: 7 * 60 + 30, to: 9 * 60)) == at(9))
    }

    @Test func outsideTheWindowOrWithQuietHoursOffNothingIsHeld() {
        #expect(release(at(12), hours()) == nil)
        #expect(release(at(8), hours()) == nil)
        #expect(release(at(23), hours(on: false)) == nil)
        #expect(release(at(23), hours(from: 600, to: 600)) == nil)
    }

    @Test func aTurnStartedMomentsAgoIsNotHeld() {
        let raised = at(23)
        #expect(release(raised, startedAt: raised.addingTimeInterval(-QuietAlerts.waitingWindow + 1), hours()) == nil)
        #expect(release(raised, startedAt: raised.addingTimeInterval(-QuietAlerts.waitingWindow), hours()) == at(32))
    }

    @Test func aChangedWindowMovesTheRelease() {
        #expect(release(at(23), hours(to: 6 * 60)) == at(30))
        #expect(release(at(23), hours(from: 23 * 60 + 30, to: 6 * 60)) == nil)
    }
}
