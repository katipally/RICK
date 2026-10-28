import Foundation
import Observation
import RChat
import RStore

/// Read-only rows loaded a page at a time: the conversations before the live one for Home, or one conversation for History.
@MainActor @Observable
final class HistoryFeed {
    enum Source: Equatable {
        /// Every conversation except this one (nil for none), newest first.
        case earlier(than: String?)
        case segment(String)
    }

    struct Item: Identifiable {
        let message: DisplayMessage
        let seq: Int
        let segmentID: String
        let segmentStartedAt: Date
        let startsSegment: Bool
        var id: String { message.id }
    }

    private static let pageSize = 30

    private(set) var items: [Item] = []
    private(set) var hasOlder = false
    private(set) var hasNewer = false
    /// False until the first page has arrived, so a spinner shows only for that wait.
    private(set) var isReady = false
    private(set) var failure: String?

    @ObservationIgnored private let sessions: SessionManager
    @ObservationIgnored private var source = Source.earlier(than: nil)
    @ObservationIgnored private var cursor: SessionManager.HistoryCursor?
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var generation = 0

    init(sessions: SessionManager) { self.sessions = sessions }

    private static func items(_ rows: [SessionManager.HistoryRow]) -> [Item] {
        rows.flatMap { row in
            DisplayMessage.rows(from: [row.message]).map {
                Item(message: $0, seq: row.message.seq, segmentID: row.segmentID, segmentStartedAt: row.segmentStartedAt, startsSegment: row.startsSegment)
            }
        }
    }

    /// Replaces the rows with the newest page of `source`, or the page ending at message `focus` plus the ones after it.
    /// `beforeInsert` runs in the same step as the swap, so the view can note where it was scrolled.
    func reset(_ source: Source, focus: Int? = nil, beforeInsert: () -> Void = {}) async {
        generation += 1
        let mine = generation
        isLoading = false
        self.source = source
        do {
            let first: SessionManager.HistoryPage
            var rows: [SessionManager.HistoryRow]
            var newer = false
            switch source {
            case .earlier(let current):
                first = try await sessions.earlierMessages(excluding: current, limit: Self.pageSize)
                rows = first.rows
            case .segment(let id):
                first = try await sessions.page(inSegment: id, before: focus.map { $0 + 1 }, limit: Self.pageSize)
                rows = first.rows
                if let focus {
                    let tail = try await sessions.page(inSegment: id, after: focus, limit: Self.pageSize)
                    rows += tail.rows
                    newer = tail.hasMore
                }
            }
            guard mine == generation else { return }
            beforeInsert()
            items = Self.items(rows)
            cursor = first.next
            hasOlder = first.next != nil
            hasNewer = newer
            failure = nil
        } catch {
            guard mine == generation else { return }
            failure = error.localizedDescription
            hasOlder = false
        }
        isReady = true
    }

    /// Starts the next older page unless one is already loading. Cheap to call on every scroll update.
    func requestOlder(beforeInsert: @escaping () -> Void) {
        guard hasOlder, !isLoading else { return }
        isLoading = true
        let mine = generation
        Task {
            defer { if mine == generation { isLoading = false } }
            do {
                let page: SessionManager.HistoryPage
                switch source {
                case .earlier(let current): page = try await sessions.earlierMessages(excluding: current, before: cursor, limit: Self.pageSize)
                case .segment(let id): page = try await sessions.page(inSegment: id, before: cursor?.beforeSeq, limit: Self.pageSize)
                }
                guard mine == generation else { return }
                beforeInsert()
                items.insert(contentsOf: Self.items(page.rows), at: 0)
                cursor = page.next
                hasOlder = page.next != nil
            } catch {
                guard mine == generation else { return }
                failure = error.localizedDescription
                hasOlder = false
            }
        }
    }

    func requestNewer() {
        guard hasNewer, !isLoading, case .segment(let id) = source, let last = items.last?.seq else { return }
        isLoading = true
        let mine = generation
        Task {
            defer { if mine == generation { isLoading = false } }
            do {
                let page = try await sessions.page(inSegment: id, after: last, limit: Self.pageSize)
                guard mine == generation else { return }
                items += Self.items(page.rows)
                hasNewer = page.hasMore
            } catch {
                guard mine == generation else { return }
                failure = error.localizedDescription
                hasNewer = false
            }
        }
    }
}
