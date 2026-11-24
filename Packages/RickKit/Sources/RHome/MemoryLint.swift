import Foundation

/// Decides what memory maintenance archives, from the facts alone. A hand-written file (no origin) is never touched, and a stated fact is archived only when its own `until` has passed.
public enum MemoryLint {
    public static let staleDays = 60

    public enum Action: Sendable, Equatable {
        case archive(id: String, reason: MemoryArchiveReason, by: String)
        /// The kept copy of a duplicate takes on the confirmations of those archived.
        case confirm(id: String, confirmations: Int)
    }

    /// `today` is `YYYY-MM-DD`. O(F) to classify and group by hash, O(G log G) to rank each group of G duplicates.
    public static func plan(_ facts: [MemoryFact], today: String, now: Date) -> [Action] {
        let cutoff = MemoryStore.day(now.addingTimeInterval(-Double(staleDays) * 86_400))
        var actions: [Action] = []
        var groups: [String: [MemoryFact]] = [:]
        for fact in facts where !fact.origin.isEmpty {
            if fact.isExpired(on: today) { actions.append(.archive(id: fact.id, reason: .expired, by: "lint")); continue }
            if isStale(fact, cutoff: cutoff) { actions.append(.archive(id: fact.id, reason: .stale, by: "lint")); continue }
            groups["\(fact.origin)\u{1F}\(fact.kind.rawValue)\u{1F}\(MemoryStore.dedupeKey(fact.text))", default: []].append(fact)
        }
        for (_, group) in groups.sorted(by: { $0.key < $1.key }) where group.count > 1 {
            let ranked = group.sorted { ($0.status, $0.confirmations, $0.created, $1.id) > ($1.status, $1.confirmations, $1.created, $0.id) }
            let keeper = ranked[0], others = ranked.dropFirst().filter { isTouchable($0) }
            guard !others.isEmpty else { continue }
            actions += others.map { .archive(id: $0.id, reason: .duplicate, by: keeper.id) }
            if isTouchable(keeper) { actions.append(.confirm(id: keeper.id, confirmations: keeper.confirmations + others.map(\.confirmations).reduce(0, +))) }
        }
        return actions
    }

    private static func isTouchable(_ fact: MemoryFact) -> Bool { !fact.origin.isEmpty && fact.status != .stated }

    private static func isStale(_ fact: MemoryFact, cutoff: String) -> Bool {
        guard isTouchable(fact), fact.confirmations <= 1 else { return false }
        if fact.kind == .plan { return (fact.on ?? MemoryStore.day(fact.lastSeen)) < cutoff }
        return fact.origin == "chat" && fact.status == .tentative && MemoryStore.day(fact.lastSeen) < cutoff
    }
}
