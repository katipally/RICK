import Foundation
import Testing
@testable import RHome

private let utc: Calendar = { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!; return calendar }()
private func at(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }

struct SpendLedgerTests {
    @Test func spendingAddsUpByKindAndWatch() {
        let ledger = SpendLedger(url: nil, calendar: utc), now = at("2026-12-04T12:00:00Z")
        ledger.add(1.5, .chat, now: now)
        ledger.add(0.5, .background, now: now)
        ledger.add(0.25, .watch("a_1"), now: now)
        ledger.add(0.25, .watch("a_1"), now: now)
        ledger.add(-3, .chat, now: now)
        ledger.add(.nan, .chat, now: now)
        #expect(ledger.month(now: now) == SpendLedger.Month(month: "2026-12", total: 2.5, background: 1, byWatch: ["a_1": 0.5]))
    }

    @Test func aNewMonthStartsAtZero() {
        let ledger = SpendLedger(url: nil, calendar: utc)
        ledger.add(9, .chat, now: at("2026-12-31T23:59:00Z"))
        #expect(ledger.month(now: at("2027-01-01T00:01:00Z")) == SpendLedger.Month(month: "2027-01"))
        ledger.add(1, .background, now: at("2027-01-01T00:02:00Z"))
        #expect(ledger.month(now: at("2027-01-02T00:00:00Z")).total == 1)
    }

    @Test func backgroundWorkStopsAtEightyPercentAndChatAtTheCap() {
        let ledger = SpendLedger(url: nil, calendar: utc), now = at("2026-12-04T12:00:00Z")
        ledger.add(7.9, .chat, now: now)
        #expect(ledger.allows(.background, cap: 10, now: now) && ledger.allows(.watch("a_1"), cap: 10, now: now))
        ledger.add(0.1, .chat, now: now)
        #expect(!ledger.allows(.background, cap: 10, now: now) && !ledger.allows(.watch("a_1"), cap: 10, now: now) && ledger.allows(.chat, cap: 10, now: now))
        ledger.add(2, .chat, now: now)
        #expect(!ledger.allows(.chat, cap: 10, now: now))
        #expect(ledger.allows(.background, cap: 0, now: now), "a cap of 0 is no limit")
    }

    @Test func theMonthSurvivesARelaunchInAPrivateFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = at("2026-12-04T12:00:00Z")
        SpendLedger(url: url, calendar: utc).add(3, .watch("a_2"), now: now)
        #expect(SpendLedger(url: url, calendar: utc).month(now: now).byWatch == ["a_2": 3])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }
}
