import Foundation
import os

/// What one turn may spend in input plus output tokens, cached ones included, and the day's limit across every turn. Only a model billed per token gets one.
public struct TokenAllowance: Sendable {
    /// A cloud chat turn sends 15k to 30k tokens a round and a long computer-use turn reaches about 2M over 30 rounds, so this stops only a runaway.
    public static let turnDefault = 2_000_000
    /// About ten long computer-use turns or a few hundred chat turns, most of it cache reads at a tenth of the input price.
    public static let dayDefault = 20_000_000
    /// A watch run, background task or phone message runs with nobody watching, so it stops at about a dozen rounds of a 40k context.
    public static let unattendedDefault = 500_000
    /// The smallest and largest limit Settings takes, so a typo can neither stop every turn at once nor remove the ceiling.
    public static let range = 50_000...1_000_000_000

    public var turn: Int
    public var day: Int
    public var ledger: TokenLedger
    /// The month's spending and its limit in US dollars, for a chat turn held to it; nil for every other turn.
    public var monthly: (ledger: SpendLedger, cap: Double)?
    public init(turn: Int, day: Int, ledger: TokenLedger, monthly: (ledger: SpendLedger, cap: Double)? = nil) { self.turn = turn; self.day = day; self.ledger = ledger; self.monthly = monthly }
}

/// What background learning may spend: its own day count and cap (the unattended limit), the shared day ledger, and whether the network is up.
public struct SideAllowance: Sendable {
    public var background: TokenLedger
    public var backgroundLimit: Int
    public var day: TokenLedger
    public var dayLimit: Int
    public var online: Bool
    public init(background: TokenLedger, backgroundLimit: Int, day: TokenLedger, dayLimit: Int, online: Bool) {
        self.background = background; self.backgroundLimit = backgroundLimit; self.day = day; self.dayLimit = dayLimit; self.online = online
    }
}

extension Notification.Name {
    /// Posted after the day's token count changes.
    public static let rickUsageChanged = Notification.Name("rickUsageChanged")
}

/// The tokens the selected model used today across every turn, kept in `usage.json` so a relaunch keeps the count.
/// The day is the local calendar date at each read, in the time zone in effect then: a new date, from midnight, a zone change or a clock set either way, starts at zero, and a count never carries into another date.
/// O(1) per read and per add, plus one small file write per add.
public final class TokenLedger: Sendable {
    public struct Day: Codable, Sendable, Equatable {
        /// The local date, `yyyy-MM-dd`.
        public var date: String
        public var used = 0
        /// Tokens Continue allowed past the day's limit.
        public var granted = 0
        public init(date: String, used: Int = 0, granted: Int = 0) { self.date = date; self.used = used; self.granted = granted }
    }

    private let url: URL?
    private let calendar: Calendar
    private let state: OSAllocatedUnfairLock<Day>

    /// A nil `url` keeps the count in memory only.
    public init(url: URL?, calendar: Calendar = .autoupdatingCurrent, now: Date = .now) {
        self.url = url; self.calendar = calendar
        let saved = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Day.self, from: $0) }
        state = OSAllocatedUnfairLock(initialState: saved ?? Day(date: ""))
        _ = today(now: now)
    }

    /// Today's count. Reading it on a new date resets it.
    public func today(now: Date = .now) -> Day {
        let date = key(now)
        return state.withLock { day in
            if day.date != date { day = Day(date: date) }
            return day
        }
    }

    public func add(_ tokens: Int, now: Date = .now) {
        guard tokens > 0 else { return }
        let date = key(now)
        state.withLock { day in
            if day.date != date { day = Day(date: date) }
            day.used += tokens
            write(day)
        }
        announce()
    }

    /// Whether today's use has reached `limit` plus what Continue allowed.
    public func isSpent(limit: Int, now: Date = .now) -> Bool {
        let day = today(now: now)
        return day.used >= limit + day.granted
    }

    /// Lets one more turn of `tokens` run today when the day is spent. Returns whether it did.
    @discardableResult
    public func extendIfSpent(by tokens: Int, limit: Int, now: Date = .now) -> Bool {
        let date = key(now)
        let extended = state.withLock { day in
            if day.date != date { day = Day(date: date) }
            guard day.used >= limit + day.granted else { return false }
            day.granted = day.used - limit + tokens
            write(day)
            return true
        }
        if extended { announce() }
        return extended
    }

    /// When today's count starts again: the next local midnight, a daylight saving change included.
    public func resets(now: Date = .now) -> Date {
        calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
    }

    private func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Called under the lock, so two writes never land out of order. The file is a few dozen bytes.
    private func write(_ day: Day) {
        guard let url else { return }
        do {
            try JSONEncoder().encode(day).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { RickLog.error("Could not save today's token count: \(error.localizedDescription)") }
    }

    /// Outside the lock, since an observer may read the count at once.
    private func announce() { NotificationCenter.default.post(name: .rickUsageChanged, object: nil) }
}
