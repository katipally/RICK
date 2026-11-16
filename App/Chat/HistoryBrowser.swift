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

    private(set) var entries: [Entry] = [] { didSet { revision &+= 1 } }
    /// Every side chat, kept apart from the paged list so an old one still shows. Empty while searching.
    private(set) var sideEntries: [Entry] = []
    private(set) var hasMore = false
    private(set) var isLoaded = false
    private(set) var isSearching = false
    private(set) var failure: String?

    @ObservationIgnored private let sessions: SessionManager
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var cursor: SessionManager.SegmentCursor?
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var generation = 0
    /// Counts changes to `entries`, which is what the grouped list is cached against.
    @ObservationIgnored private var revision = 0
    @ObservationIgnored fileprivate var groupCache: GroupCache?
    /// How many times the grouping was built, not served from the cache.
    @ObservationIgnored private(set) var groupBuilds = 0

    init(sessions: SessionManager) { self.sessions = sessions }

    /// Replaces the list with the first page for `query` (all conversations when blank).
    func show(query text: String) async {
        generation += 1
        let mine = generation
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoading = false
        do {
            let (page, next) = try await fetch(after: nil)
            guard mine == generation else { return }
            let sides = try await query.isEmpty ? sessions.sideChats() : []
            guard mine == generation else { return }
            entries = page
            sideEntries = sides.map { Entry(summary: $0, hit: nil) }
            cursor = next
            hasMore = next != nil
            failure = nil
        } catch {
            guard mine == generation else { return }
            failure = ChatStore.storageFailure(error)
            hasMore = false
        }
        isSearching = !query.isEmpty
        isLoaded = true
    }

    func loadMore() {
        guard hasMore, !isLoading else { return }
        isLoading = true
        let mine = generation
        Task {
            defer { if mine == generation { isLoading = false } }
            do {
                let (page, next) = try await fetch(after: cursor)
                guard mine == generation else { return }
                entries += page
                cursor = next
                hasMore = next != nil
            } catch {
                guard mine == generation else { return }
                failure = ChatStore.storageFailure(error)
                hasMore = false
            }
        }
    }

    func remove(_ id: String) { entries.removeAll { $0.id == id }; sideEntries.removeAll { $0.id == id } }

    func rename(_ id: String, to title: String?) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].summary.title = title }
        if let index = sideEntries.firstIndex(where: { $0.id == id }) { sideEntries[index].summary.title = title }
    }

    func setPinnedFacts(_ id: String, _ facts: [String]) {
        let kept = facts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let shown = Array(kept.prefix(SessionManager.maxPinnedFacts))
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].summary.pinnedFacts = shown }
        if let index = sideEntries.firstIndex(where: { $0.id == id }) { sideEntries[index].summary.pinnedFacts = shown }
    }

    func setArchived(_ id: String, _ archived: Bool) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].summary.archived = archived }
        if let index = sideEntries.firstIndex(where: { $0.id == id }) { sideEntries[index].summary.archived = archived }
    }

    private func fetch(after cursor: SessionManager.SegmentCursor?) async throws -> ([Entry], SessionManager.SegmentCursor?) {
        if query.isEmpty {
            let page = try await sessions.segments(after: cursor)
            return (page.items.map { Entry(summary: $0, hit: nil) }, page.next)
        }
        let page = try await sessions.search(query, after: cursor)
        return (page.hits.map { Entry(summary: $0.summary, hit: $0) }, page.next)
    }
}

/// The day a chat was last active, as the list groups it.
enum DayBucket: CaseIterable {
    case today, yesterday, earlier

    var title: LocalizedStringKey {
        switch self { case .today: "Today"; case .yesterday: "Yesterday"; case .earlier: "Earlier" }
    }

    static func of(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> DayBucket {
        if calendar.isDate(date, inSameDayAs: now) { return .today }
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: now) else { return .earlier }
        return calendar.isDate(date, inSameDayAs: yesterday) ? .yesterday : .earlier
    }
}

/// One day's chats in the list.
struct DayGroup: Identifiable {
    let bucket: DayBucket
    let entries: [HistoryBrowser.Entry]
    var id: DayBucket { bucket }
}

fileprivate struct GroupCache {
    let revision: Int
    let excluding: String?
    let day: Date
    let calendar: Calendar
    let groups: [DayGroup]
}

extension HistoryBrowser {
    /// `entries` split by day in their order, skipping `excluding`. O(entries) the first time it is asked after `entries` or the day changed, O(1) after.
    func grouped(excluding id: String?, now: Date = .now, calendar: Calendar = .current) -> [DayGroup] {
        let day = calendar.startOfDay(for: now)
        if let cache = groupCache, cache.revision == revision, cache.excluding == id, cache.day == day, cache.calendar == calendar { return cache.groups }
        var buckets: [DayBucket: [Entry]] = [:]
        for entry in entries where entry.id != id && !entry.summary.side { buckets[.of(entry.summary.lastActivityAt, now: now, calendar: calendar), default: []].append(entry) }
        let groups = DayBucket.allCases.compactMap { bucket in buckets[bucket].map { DayGroup(bucket: bucket, entries: $0) } }
        groupCache = GroupCache(revision: revision, excluding: id, day: day, calendar: calendar, groups: groups)
        groupBuilds += 1
        return groups
    }
}
