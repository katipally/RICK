import Foundation
import Testing
@testable import RHome

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func at(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

private func ledgerFile() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("rick-usage-\(UUID().uuidString).json") }

@Test func theDaysCountSurvivesARelaunchAndStartsAgainAtLocalMidnight() {
    let url = ledgerFile(), utc = calendar("UTC")
    defer { try? FileManager.default.removeItem(at: url) }
    TokenLedger(url: url, calendar: utc, now: at("2026-11-26T10:00:00Z")).add(1_200, now: at("2026-11-26T10:00:00Z"))
    let relaunched = TokenLedger(url: url, calendar: utc, now: at("2026-11-26T23:59:00Z"))
    #expect(relaunched.today(now: at("2026-11-26T23:59:00Z")).used == 1_200)
    #expect(relaunched.resets(now: at("2026-11-26T23:59:00Z")) == at("2026-11-27T00:00:00Z"))
    #expect(relaunched.today(now: at("2026-11-27T00:00:01Z")).used == 0, "a new local date starts at zero")
}

@Test func aZoneOrClockChangeNeverCarriesACountIntoAnotherDate() {
    let url = ledgerFile()
    defer { try? FileManager.default.removeItem(at: url) }
    TokenLedger(url: url, calendar: calendar("UTC")).add(5_000, now: at("2026-11-26T23:30:00Z"))
    let moved = TokenLedger(url: url, calendar: calendar("Europe/Berlin"), now: at("2026-11-26T23:30:00Z"))
    #expect(moved.today(now: at("2026-11-26T23:30:00Z")).used == 0, "in Berlin it is already the 27th")
    let setBack = TokenLedger(url: nil, calendar: calendar("UTC"))
    setBack.add(700, now: at("2026-11-26T12:00:00Z"))
    #expect(setBack.today(now: at("2026-11-25T12:00:00Z")).used == 0)
}

@Test func aSpentDayIsDetectedAndContinueAllowsExactlyOneMoreTurn() {
    let ledger = TokenLedger(url: nil, calendar: calendar("UTC")), now = at("2026-11-26T09:00:00Z")
    #expect(!ledger.extendIfSpent(by: 500, limit: 1_000, now: now), "a day with room left needs no Continue")
    ledger.add(1_100, now: now)
    #expect(ledger.isSpent(limit: 1_000, now: now))
    #expect(ledger.extendIfSpent(by: 500, limit: 1_000, now: now))
    #expect(!ledger.isSpent(limit: 1_000, now: now))
    ledger.add(499, now: now)
    #expect(!ledger.isSpent(limit: 1_000, now: now))
    ledger.add(1, now: now)
    #expect(ledger.isSpent(limit: 1_000, now: now), "the allowance is one turn, counted from where the day stood")
    #expect(ledger.today(now: at("2026-11-27T09:00:00Z")).granted == 0, "what Continue allowed ends with the day")
}

@Test func aZeroOrNegativeRoundAddsNothing() {
    let ledger = TokenLedger(url: nil, calendar: calendar("UTC")), now = at("2026-11-26T09:00:00Z")
    ledger.add(0, now: now); ledger.add(-5, now: now)
    #expect(ledger.today(now: now).used == 0)
}
