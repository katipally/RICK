import Foundation

/// Decides what memory maintenance archives, from the facts alone. A hand-written file (no origin) is never touched, and a confirmed fact is archived only when its own `until` has passed.
/// A fact edited outside Rick or in Settings, or pinned (`isProtected`), is never archived as stale or a duplicate either. Nothing is deleted: an archived fact is journaled and can be restored.
public enum MemoryLint {
    public static let staleDays = 60
    public static let lessonUnusedDays = 45, lessonIdleDays = 90, lessonMisses = 3, maxLessons = 60
    /// A tombstone is kept this long, which outlasts any device being away from iCloud for a while.
    public static let tombstoneDays = 90

    /// Whether a tombstone forgotten at `date` may go. False for nil (no tombstone).
    public static func isExpired(tombstone date: Date?, now: Date) -> Bool {
        date.map { now.timeIntervalSince($0) > Double(tombstoneDays) * 86_400 } ?? false
    }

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

    /// Lessons only. Protected lessons are never touched. Archive `.stale` when never injected over 45 days after it was created or its counting began (`MemoryUsage.since`), or last injected over 90 days ago;
    /// `.contradicted` when misses >= 3 and misses * 2 >= injected; past 60 live lessons, the least recently injected go `.stale`. A lesson with no usage entry is not counted yet, so it is never unused. O(L log L).
    public static func planLessons(_ lessons: [MemoryFact], usage: [String: MemoryUsage], now: Date) -> [Action] {
        let day = 86_400.0
        var actions: [Action] = [], live: [(fact: MemoryFact, last: Date)] = []
        for lesson in lessons where !lesson.isProtected {
            let use = usage[lesson.id] ?? MemoryUsage()
            let unused = usage[lesson.id].map { $0.injected == 0 && now.timeIntervalSince(max(lesson.created, $0.since ?? lesson.created)) > Double(lessonUnusedDays) * day } ?? false
            let idle = use.lastInjected.map { now.timeIntervalSince($0) > Double(lessonIdleDays) * day } ?? false
            if use.misses >= lessonMisses && use.misses * 2 >= use.injected { actions.append(.archive(id: lesson.id, reason: .contradicted, by: "lint")) }
            else if unused || idle { actions.append(.archive(id: lesson.id, reason: .stale, by: "lint")) }
            else { live.append((lesson, use.lastInjected ?? lesson.created)) }
        }
        let room = max(maxLessons - lessons.filter(\.isProtected).count, 0)
        actions += live.sorted { $0.last != $1.last ? $0.last > $1.last : $0.fact.id < $1.fact.id }.dropFirst(room)
            .map { .archive(id: $0.fact.id, reason: .stale, by: "lint") }
        return actions
    }

    private static func isTouchable(_ fact: MemoryFact) -> Bool { !fact.isProtected && fact.status != .confirmed }

    private static func isStale(_ fact: MemoryFact, cutoff: String) -> Bool {
        guard isTouchable(fact), fact.confirmations <= 1 else { return false }
        if fact.kind == .plan { return (fact.on ?? MemoryStore.day(fact.lastSeen)) < cutoff }
        return fact.origin == "chat" && fact.status == .tentative && MemoryStore.day(fact.lastSeen) < cutoff
    }
}
