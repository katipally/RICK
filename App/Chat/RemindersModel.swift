import Foundation
import Observation
import RStore

/// Where a snoozed reminder comes back.
enum SnoozeChoice: CaseIterable, Identifiable {
    case quarterHour, hour, tomorrow
    var id: Self { self }

    var label: String {
        switch self {
        case .quarterHour: String(localized: "In 15 minutes")
        case .hour: String(localized: "In 1 hour")
        case .tomorrow: String(localized: "Tomorrow morning")
        }
    }

    /// Tomorrow morning is 9:00 the next day in `calendar`.
    func until(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .quarterHour: now.addingTimeInterval(900)
        case .hour: now.addingTimeInterval(3600)
        case .tomorrow: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: 1, to: now) ?? now) ?? now.addingTimeInterval(86_400)
        }
    }
}

/// History > Reminders: what is due, what is coming and what is finished, each a page at a time so thousands cost no more than a screenful.
@MainActor @Observable
final class RemindersModel {
    struct Bucket: Equatable {
        var items: [Reminder] = []
        var total = 0
        var hasMore: Bool { items.count < total }
    }

    static let pageSize = 50
    private(set) var due = Bucket()
    private(set) var upcoming = Bucket()
    private(set) var finished = Bucket()
    private(set) var isLoaded = false
    private(set) var failure: String?

    @ObservationIgnored private let store: ReminderStore
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var loading: Set<ReminderStore.Scope> = []

    init(store: ReminderStore, now: @escaping () -> Date = { Date() }) { self.store = store; self.now = now }

    var isEmpty: Bool { due.total + upcoming.total + finished.total == 0 }

    func bucket(_ scope: ReminderStore.Scope) -> Bucket {
        switch scope { case .due: due; case .upcoming: upcoming; case .finished: finished }
    }

    /// Reads again what is on screen: the first page of each part, or as many rows as were already loaded, so a change does not scroll the list back. O(rows shown).
    func refresh() async {
        let moment = now()
        do {
            let counts = try await store.counts(now: moment)
            async let due = fetch(.due, total: counts.due, at: moment), upcoming = fetch(.upcoming, total: counts.upcoming, at: moment), finished = fetch(.finished, total: counts.finished, at: moment)
            (self.due, self.upcoming, self.finished) = try await (due, upcoming, finished)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        isLoaded = true
    }

    private func fetch(_ scope: ReminderStore.Scope, total: Int, at moment: Date) async throws -> Bucket {
        Bucket(items: try await store.page(scope, now: moment, limit: max(bucket(scope).items.count, Self.pageSize)), total: total)
    }

    /// Appends the next page of one part. Called as its last row appears.
    func loadMore(_ scope: ReminderStore.Scope) {
        let current = bucket(scope)
        guard current.hasMore, loading.insert(scope).inserted else { return }
        Task {
            defer { loading.remove(scope) }
            guard let page = try? await store.page(scope, now: now(), limit: Self.pageSize, offset: current.items.count), !page.isEmpty else { return }
            let known = Set(bucket(scope).items.map(\.id))
            apply(scope) { $0.items += page.filter { !known.contains($0.id) } }
        }
    }

    private func apply(_ scope: ReminderStore.Scope, _ change: (inout Bucket) -> Void) {
        switch scope {
        case .due: change(&due)
        case .upcoming: change(&upcoming)
        case .finished: change(&finished)
        }
    }

    func complete(_ id: String) async throws { try await store.complete(id, now: now()); await refresh() }
    func snooze(_ id: String, _ choice: SnoozeChoice) async throws { try await store.snooze(id, until: choice.until(from: now())); await refresh() }
    func delete(_ id: String) async throws { try await store.remove(id); await refresh() }
}
