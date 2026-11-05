import Observation
import RStore

/// The History list: every conversation newest first, or the ones matching a search, loaded a page at a time.
@MainActor @Observable
final class HistoryBrowser {
    struct Entry: Identifiable {
        var summary: SessionManager.SegmentSummary
        let hit: SessionManager.SearchHit?
        var id: String { summary.id }
    }

    private(set) var entries: [Entry] = []
    private(set) var hasMore = false
    private(set) var isLoaded = false
    private(set) var isSearching = false
    private(set) var failure: String?

    @ObservationIgnored private let sessions: SessionManager
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var cursor: SessionManager.SegmentCursor?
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
            let (page, next) = try await fetch(after: nil)
            guard mine == generation else { return }
            entries = page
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

    func remove(_ id: String) { entries.removeAll { $0.id == id } }

    func rename(_ id: String, to title: String?) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].summary.title = title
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
