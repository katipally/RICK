import Foundation
import os

/// What a model call is charged to: a chat with the person, background work, or one watch (which is background work too).
public enum SpendTag: Sendable, Hashable { case chat, background, watch(String) }

extension Notification.Name {
    /// Posted after the month's spending changes.
    public static let rickSpendChanged = Notification.Name("rickSpendChanged")
}

/// What model use cost this calendar month, in US dollars, kept in `spend.json` so a relaunch keeps it. A new local month starts at zero.
/// O(1) per read and per add, plus one small file write per add.
public final class SpendLedger: Sendable {
    public struct Month: Codable, Sendable, Equatable {
        /// The local month, `yyyy-MM`.
        public var month: String
        public var total: Double
        /// The part spent by background work, watches included.
        public var background: Double
        public var byWatch: [String: Double]
        public init(month: String, total: Double = 0, background: Double = 0, byWatch: [String: Double] = [:]) { self.month = month; self.total = total; self.background = background; self.byWatch = byWatch }
    }

    /// Background work stops at this share of the cap, so the person's own chats keep the rest.
    static let backgroundShare = 0.8

    private let url: URL?
    private let calendar: Calendar
    private let state: OSAllocatedUnfairLock<Month>

    /// A nil `url` keeps the month in memory only.
    public init(url: URL?, calendar: Calendar = .autoupdatingCurrent) {
        self.url = url; self.calendar = calendar
        let saved = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Month.self, from: $0) }
        state = OSAllocatedUnfairLock(initialState: saved ?? Month(month: ""))
    }

    /// This month's spending. Reading it in a new month resets it.
    public func month(now: Date = .now) -> Month {
        let key = key(now)
        return state.withLock { month in
            if month.month != key { month = Month(month: key) }
            return month
        }
    }

    public func add(_ usd: Double, _ tag: SpendTag, now: Date = .now) {
        guard usd > 0, usd.isFinite else { return }
        let key = key(now)
        state.withLock { month in
            if month.month != key { month = Month(month: key) }
            month.total += usd
            switch tag {
            case .chat: break
            case .background: month.background += usd
            case .watch(let id): month.background += usd; month.byWatch[id, default: 0] += usd
            }
            write(month)
        }
        NotificationCenter.default.post(name: .rickSpendChanged, object: nil)
    }

    /// Whether work charged to `tag` may start under a monthly `cap`. A cap of 0 is no limit; a chat may spend up to the cap, everything else up to `backgroundShare` of it.
    public func allows(_ tag: SpendTag, cap: Double, now: Date = .now) -> Bool {
        guard cap > 0 else { return true }
        let total = month(now: now).total
        return tag == .chat ? total < cap : total < cap * Self.backgroundShare
    }

    private func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    /// Called under the lock, so two writes never land out of order.
    private func write(_ month: Month) {
        guard let url else { return }
        do {
            try JSONEncoder().encode(month).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { RickLog.error("Could not save this month's spending: \(error.localizedDescription)") }
    }
}
