import Foundation

/// A moment when Rick must not interrupt.
public enum ProactiveSuppression: String, Codable, Sendable, CaseIterable { case meeting, fullscreen, notchOpen, typing, focus }

public struct ProactiveDecision: Equatable, Sendable {
    /// `deferred` is an urgent (or snoozed) item waiting for the next allowed moment; it is never shown during a suppression.
    public enum Outcome: String, Codable, Sendable { case silent, briefOnly, pill, pillAndNotification, deferred }
    public enum Reason: String, Codable, Sendable {
        case off, source, empty, expired, declined, snoozed, duplicate, lowConfidence, fyi, volume, boot, quiet
        case meeting, fullscreen, notchOpen, typing, focus, cooldown, budget, confident, urgent
    }
    public var outcome: Outcome
    public var reason: Reason

    static func silent(_ r: Reason) -> Self { .init(outcome: .silent, reason: r) }
    static func briefOnly(_ r: Reason) -> Self { .init(outcome: .briefOnly, reason: r) }
    static func deferred(_ r: Reason) -> Self { .init(outcome: .deferred, reason: r) }
    static func pill(_ r: Reason = .confident, notify: Bool = false) -> Self { .init(outcome: notify ? .pillAndNotification : .pill, reason: r) }

    init(outcome: Outcome, reason: Reason) { self.outcome = outcome; self.reason = reason }
}

extension ProactiveSuppression {
    var reason: ProactiveDecision.Reason {
        switch self {
        case .meeting: .meeting
        case .fullscreen: .fullscreen
        case .notchOpen: .notchOpen
        case .typing: .typing
        case .focus: .focus
        }
    }
}

/// The interruption policy as one pure function of the suggestion and a snapshot of the world, so every rule is testable without a clock or a screen.
public enum ProactivePolicy {
    /// What a day may hold, in pills the person did not ask for. Urgent items are not counted and not capped.
    public static func dailyBudget(_ volume: ProactiveVolume) -> Int {
        switch volume { case .off: 0; case .low: 2; case .normal: 5; case .high: 10 }
    }

    /// The least a non-urgent suggestion's score may be, before the budget used so far raises it.
    public static func baseThreshold(_ volume: ProactiveVolume) -> Double {
        switch volume { case .off: 1; case .low: 0.85; case .normal: 0.7; case .high: 0.55 }
    }

    /// Spreads nudges further apart at low volume and closer at high.
    static func spacing(_ volume: ProactiveVolume) -> Double {
        switch volume { case .off, .low: 2; case .normal: 1; case .high: 0.5 }
    }

    /// Below this a suggestion is not worth even a line in the brief.
    static let briefFloor = 0.4
    /// A low-urgency suggestion has to be this much surer.
    static let lowUrgencyPenalty = 0.15
    /// The threshold climbs by this much as the budget fills, so the day's last nudge must be a better one.
    static let budgetRamp = 0.15
    static let bootHold: TimeInterval = 120
    static let dedupeWindow: TimeInterval = 24 * 3_600
    /// Fewest seconds between two non-urgent pills of any kind, at normal volume.
    static let minGap: TimeInterval = 300
    static let longestCooldown: TimeInterval = 24 * 3_600
    /// A streak of dismissals older than this is forgotten.
    static let streakMemory: TimeInterval = 3 * 24 * 3_600
    /// Dismissals in a row before a kind starts backing off.
    static let streakGrace = 2

    /// Seconds before another pill of this kind, at normal volume.
    static func cooldown(_ kind: Suggestion.Kind) -> TimeInterval {
        switch kind {
        case .reminder: 600
        case .promise, .followUp, .other: 1_800
        case .memory: 2_700
        case .stuck: 3_600
        case .meeting, .brief: 0
        }
    }

    enum Block: Equatable {
        case never
        case snoozed(until: Date)
    }

    struct Snapshot {
        var now: Date
        var settings: ProactiveSettings
        var calendar: Calendar
        var blockers: [ProactiveSuppression]
        var sinceLaunch: TimeInterval
        var usedToday: Int
        var lastOfKind: Date?
        var lastAny: Date?
        var streak: Int
        var block: Block?
        var deliveredAt: Date?
        /// A notch can show the pill; when none can, a notification carries the nudge.
        var pillVisible: Bool
    }

    static func decide(_ s: Suggestion, _ n: Snapshot) -> ProactiveDecision {
        let settings = n.settings
        guard settings.enabled else { return .silent(.off) }
        guard !s.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, s.card?.isEmpty != true else { return .silent(.empty) }
        if let end = s.expires, end <= n.now { return .silent(.expired) }
        switch n.block {
        case .never?: return .silent(.declined)
        case .snoozed?: return .deferred(.snoozed)
        case nil: break
        }
        guard settings.allows(s.kind) else { return .silent(.source) }
        if let at = n.deliveredAt, n.now.timeIntervalSince(at) < dedupeWindow { return .silent(.duplicate) }
        let blocker = n.blockers.first
        if s.urgency == .urgent {
            return blocker.map { .deferred($0.reason) } ?? .pill(.urgent, notify: true)
        }
        let quiet = settings.isQuiet(at: n.now, calendar: n.calendar)
        if s.kind == .brief {
            if let blocker { return .deferred(blocker.reason) }
            if n.sinceLaunch < bootHold { return .deferred(.boot) }
            return quiet ? .deferred(.quiet) : .pill()
        }
        let score = s.confidence - (s.urgency == .low ? lowUrgencyPenalty : 0)
        guard score >= briefFloor else { return .silent(.lowConfidence) }
        if s.audience == .fyi { return .briefOnly(.fyi) }
        let budget = dailyBudget(settings.volume)
        if settings.volume == .off { return .briefOnly(.volume) }
        let ramp = budgetRamp * min(1, Double(n.usedToday) / Double(budget))
        guard score >= baseThreshold(settings.volume) + ramp else { return .briefOnly(.lowConfidence) }
        if n.sinceLaunch < bootHold { return .briefOnly(.boot) }
        if quiet { return .briefOnly(.quiet) }
        if let blocker { return .briefOnly(blocker.reason) }
        let spacing = spacing(settings.volume)
        if let last = n.lastAny, n.now.timeIntervalSince(last) < minGap * spacing { return .briefOnly(.cooldown) }
        if let last = n.lastOfKind, n.now.timeIntervalSince(last) < kindCooldown(s.kind, spacing: spacing, streak: n.streak) { return .briefOnly(.cooldown) }
        if n.usedToday >= budget { return .briefOnly(.budget) }
        return .pill(notify: !n.pillVisible)
    }

    /// Doubles with each dismissal in a row past the grace, up to a day. A kind with no cooldown never backs off.
    static func kindCooldown(_ kind: Suggestion.Kind, spacing: Double, streak: Int) -> TimeInterval {
        let steps = max(0, streak - streakGrace)
        return min(longestCooldown, cooldown(kind) * spacing * Double(1 << min(steps, 16)))
    }
}
