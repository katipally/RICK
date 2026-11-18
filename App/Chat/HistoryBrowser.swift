import Foundation
import Observation
import RStore
import SwiftUI

/// The History list: every conversation newest first, or the ones matching a search, loaded a page at a time.
@MainActor @Observable
final class HistoryBrowser {
    struct Entry: Identifiable {
        var summary: SessionManager.SegmentSummary
        let hit: SessionManager.SearchHit?
        var id: String { summary.id }
    }

    /// One day's chat with the older same-day ones folded under it.
    struct DayEntry: Identifiable {
        let day: String
        var chat: SessionManager.SegmentSummary
        var folded: [SessionManager.SegmentSummary]
        var messageCount: Int
        var id: String { day }
    }

    /// Search results; empty while browsing.
    private(set) var entries: [Entry] = []
    private(set) var days: [DayEntry] = []
    /// The day key the list was loaded on, for "Today" and "Yesterday".
    private(set) var today: String?
    var isEmpty: Bool { entries.isEmpty && days.isEmpty && sideEntries.isEmpty }
    /// Every side chat, kept apart from the paged list so an old one still shows. Empty while searching.
    private(set) var sideEntries: [Entry] = []
    private(set) var hasMore = false
    private(set) var isLoaded = false
    private(set) var isSearching = false
    private(set) var failure: String?

    @ObservationIgnored private let sessions: SessionManager
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var cursor: SessionManager.SegmentCursor?
    @ObservationIgnored private var nextDay: String?
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var generation = 0

    init(sessions: SessionManager) { self.sessions = sessions }

    /// Replaces the list with the first page for `query` (all conversations when blank).
    func show(query text: String) async {
        generation += 1
        let mine = generation
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoading = false
        do {
            if query.isEmpty {
                let page = try await sessions.dayChats()
                let sides = try await sessions.sideChats()
                let now = await sessions.today()
                guard mine == generation else { return }
                (entries, days, today) = ([], page.items.map(Self.dayEntry), now)
                sideEntries = sides.map { Entry(summary: $0, hit: nil) }
                cursor = nil
                nextDay = page.next
                hasMore = page.next != nil
            } else {
                let (page, next) = try await fetch(after: nil)
                guard mine == generation else { return }
                (entries, days, sideEntries) = (page, [], [])
                cursor = next
                nextDay = nil
                hasMore = next != nil
            }
            failure = nil
        } catch {
            guard mine == generation else { return }
            failure = ChatStore.storageFailure(error)
            hasMore = false
        }
        isSearching = !query.isEmpty
        isLoaded = true
    }

    /// The search results that belong to one section of the list.
    func results(side: Bool) -> [Entry] { entries.filter { $0.summary.side == side } }

    func loadMore() {
        guard hasMore, !isLoading else { return }
        isLoading = true
        let mine = generation
        Task {
            defer { if mine == generation { isLoading = false } }
            do {
                if query.isEmpty {
                    let page = try await sessions.dayChats(before: nextDay)
                    guard mine == generation else { return }
                    days += page.items.map(Self.dayEntry)
                    nextDay = page.next
                    hasMore = page.next != nil
                } else {
                    let (page, next) = try await fetch(after: cursor)
                    guard mine == generation else { return }
                    entries += page
                    cursor = next
                    hasMore = next != nil
                }
            } catch {
                guard mine == generation else { return }
                failure = ChatStore.storageFailure(error)
                hasMore = false
            }
        }
    }

    private static func dayEntry(_ item: SessionManager.DayChat) -> DayEntry {
        DayEntry(day: item.day, chat: item.chat, folded: item.folded, messageCount: item.messageCount)
    }

    /// Any chat the list holds, by id.
    func summary(_ id: String) -> SessionManager.SegmentSummary? {
        if let found = (entries + sideEntries).first(where: { $0.id == id }) { return found.summary }
        for day in days {
            if day.chat.id == id { return day.chat }
            if let found = day.folded.first(where: { $0.id == id }) { return found }
        }
        return nil
    }

    private func change(_ id: String, _ edit: (inout SessionManager.SegmentSummary) -> Void) {
        if let index = entries.firstIndex(where: { $0.id == id }) { edit(&entries[index].summary) }
        if let index = sideEntries.firstIndex(where: { $0.id == id }) { edit(&sideEntries[index].summary) }
        for index in days.indices {
            if days[index].chat.id == id { edit(&days[index].chat) }
            if let folded = days[index].folded.firstIndex(where: { $0.id == id }) { edit(&days[index].folded[folded]) }
        }
    }

    /// A deleted day chat hands its place to the newest chat folded under it.
    func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        sideEntries.removeAll { $0.id == id }
        for index in days.indices.reversed() {
            if days[index].chat.id == id {
                days[index].messageCount -= days[index].chat.messageCount
                if days[index].folded.isEmpty { days.remove(at: index) } else { days[index].chat = days[index].folded.removeFirst() }
            } else if let gone = days[index].folded.first(where: { $0.id == id }) {
                days[index].messageCount -= gone.messageCount
                days[index].folded.removeAll { $0.id == id }
            }
        }
    }

    func rename(_ id: String, to title: String?) { change(id) { $0.title = title } }

    func setPinnedFacts(_ id: String, _ facts: [String]) {
        let kept = facts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let shown = Array(kept.prefix(SessionManager.maxPinnedFacts))
        change(id) { $0.pinnedFacts = shown }
    }

    func setArchived(_ id: String, _ archived: Bool) { change(id) { $0.archived = archived } }

    private func fetch(after cursor: SessionManager.SegmentCursor?) async throws -> ([Entry], SessionManager.SegmentCursor?) {
        let page = try await sessions.search(query, after: cursor)
        return (page.hits.map { Entry(summary: $0.summary, hit: $0) }, page.next)
    }
}

/// How a day chat is titled: "Today, Nov 17", "Yesterday, Nov 16", then "Sun, Nov 15", in the person's locale.
enum DayTitle {
    private static let calendar = Calendar(identifier: .gregorian)

    /// The date a `yyyy-MM-dd` day key names; nil for anything else.
    static func date(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Whole days from `day` to `today`; nil when either is not a day key.
    static func age(of day: String, on today: String?) -> Int? {
        guard let date = date(day), let now = today.flatMap(date(_:)) else { return nil }
        return calendar.dateComponents([.day], from: date, to: now).day
    }

    static func text(for day: String, today: String?, locale: Locale = .current) -> String {
        guard let date = date(day) else { return day }
        let short = date.formatted(.dateTime.month(.abbreviated).day().locale(locale))
        switch age(of: day, on: today) {
        case 0: return String(localized: "Today, \(short)")
        case 1: return String(localized: "Yesterday, \(short)")
        default: return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().locale(locale))
        }
    }
}

/// A run of days under the Days header: the last seven days as plain rows, then a collapsible "Last week", then one collapsible group per month.
struct DaySection: Identifiable {
    let id: String
    /// Nil for the plain rows; a title is a group that collapses.
    let title: String?
    var days: [HistoryBrowser.DayEntry]

    /// `days` newest first, as the store pages them. O(days).
    static func build(_ days: [HistoryBrowser.DayEntry], today: String?, locale: Locale = .current) -> [DaySection] {
        var sections: [DaySection] = []
        for entry in days {
            let age = DayTitle.age(of: entry.day, on: today) ?? 0
            let (id, title): (String, String?) = switch age {
            case ..<7: ("recent", nil)
            case 7..<14: ("week", String(localized: "Last week"))
            default: ("month:" + entry.day.prefix(7), DayTitle.date(entry.day)?.formatted(.dateTime.month(.wide).year().locale(locale)) ?? String(entry.day.prefix(7)))
            }
            if sections.last?.id == id { sections[sections.count - 1].days.append(entry) }
            else { sections.append(DaySection(id: id, title: title, days: [entry])) }
        }
        return sections
    }
}
