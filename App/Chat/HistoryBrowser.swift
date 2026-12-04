import Foundation
import Observation
import RStore
import SwiftUI

/// The chat switcher's list: the main chat and the side chats, or the chats matching a search, loaded a page at a time.
@MainActor @Observable
final class HistoryBrowser {
    struct Entry: Identifiable {
        var summary: SessionManager.SegmentSummary
        let hit: SessionManager.SearchHit?
        var id: String { summary.id }
    }

    /// The main chat; nil when there is none yet and while searching.
    private(set) var main: SessionManager.SegmentSummary?
    /// Search results; empty while browsing.
    private(set) var entries: [Entry] = []
    var isEmpty: Bool { entries.isEmpty && main == nil && sideEntries.isEmpty }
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
    @ObservationIgnored private var refresh: Task<Void, Never>?

    init(sessions: SessionManager) {
        self.sessions = sessions
        Task { [weak self] in await sessions.whenRemotelyChanged { [weak self] _ in Task { @MainActor in self?.remoteChanged() } } }
    }

    /// A chat arrived or changed from another device. The browsing list reloads once for a burst; a search keeps its results until the person searches again.
    private func remoteChanged() {
        guard isLoaded, query.isEmpty else { return }
        refresh?.cancel()
        refresh = Task {
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil, query.isEmpty else { return }
            await show(query: "")
        }
    }

    /// Replaces the list with the main chat and the side chats, or the first page of results for `query`.
    func show(query text: String) async {
        generation += 1
        let mine = generation
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoading = false
        do {
            if query.isEmpty {
                let found = await sessions.mainChat()
                let sides = try await sessions.sideChats()
                guard mine == generation else { return }
                (entries, main) = ([], found)
                sideEntries = sides.map { Entry(summary: $0, hit: nil) }
                cursor = nil
                hasMore = false
            } else {
                let (page, next) = try await fetch(after: nil)
                guard mine == generation else { return }
                (entries, main, sideEntries) = (page, nil, [])
                cursor = next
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

    func loadMore() {
        guard hasMore, !isLoading, !query.isEmpty else { return }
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

    /// Any chat the list holds, by id.
    func summary(_ id: String) -> SessionManager.SegmentSummary? {
        if main?.id == id { return main }
        return (entries + sideEntries).first { $0.id == id }?.summary
    }

    private func change(_ id: String, _ edit: (inout SessionManager.SegmentSummary) -> Void) {
        if main?.id == id { edit(&main!) }
        if let index = entries.firstIndex(where: { $0.id == id }) { edit(&entries[index].summary) }
        if let index = sideEntries.firstIndex(where: { $0.id == id }) { edit(&sideEntries[index].summary) }
    }

    func remove(_ id: String) {
        if main?.id == id { main = nil }
        entries.removeAll { $0.id == id }
        sideEntries.removeAll { $0.id == id }
    }

    func rename(_ id: String, to title: String?) { change(id) { $0.title = title } }

    func setPinnedFacts(_ id: String, _ facts: [String]) {
        let kept = facts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let shown = Array(kept.prefix(SessionManager.maxPinnedFacts))
        change(id) { $0.pinnedFacts = shown }
    }

    func setArchived(_ id: String, _ archived: Bool) { change(id) { $0.archived = archived } }

    /// Pinned side chats move to the top of the list, the rest keep their order. O(side chats).
    func setPinned(_ id: String, _ pinned: Bool) {
        change(id) { $0.pinned = pinned }
        sideEntries = sideEntries.filter { $0.summary.pinned } + sideEntries.filter { !$0.summary.pinned }
    }

    private func fetch(after cursor: SessionManager.SegmentCursor?) async throws -> ([Entry], SessionManager.SegmentCursor?) {
        let page = try await sessions.search(query, after: cursor)
        return (page.hits.map { Entry(summary: $0.summary, hit: $0) }, page.next)
    }
}
