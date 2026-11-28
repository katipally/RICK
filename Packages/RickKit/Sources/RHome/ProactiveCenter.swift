import Foundation
import Observation

/// What the nudge engine asks of the world. Every probe is read at decision time, so a test swaps any of them and the clock.
@MainActor
public struct ProactiveEnvironment {
    public var now: @MainActor () -> Date = { .now }
    public var calendar: Calendar = .autoupdatingCurrent
    /// A meeting is recording or being offered.
    public var inMeeting: @MainActor () -> Bool = { false }
    public var fullscreen: @MainActor () -> Bool = { false }
    /// A notch panel is open, so the person is already looking at Rick.
    public var notchOpen: @MainActor () -> Bool = { false }
    /// The person is dictating to Rick, or a reply is running. Typing in the composer needs the notch open, which `notchOpen` covers.
    public var typing: @MainActor () -> Bool = { false }
    /// A macOS Focus is on. False when macOS will not say.
    public var focus: @MainActor () -> Bool = { false }
    /// A notch can float a pill; when none can, a nudge also goes out as a notification.
    public var pillVisible: @MainActor () -> Bool = { true }

    public init() {}
}

/// The single owner of Rick's interruption policy. Producers submit `Suggestion`s; this decides whether each is shown, held for "brief me", kept for a calmer moment, or dropped,
/// and remembers what the person declined. The notch and the notification fallback only draw what it holds. Rules and numbers: `ProactivePolicy` and docs/proactive.md.
@MainActor @Observable
public final class ProactiveCenter {
    public typealias Handler = @MainActor @Sendable (_ actionID: String) async -> Void

    /// A suggestion waiting for a calmer moment: an urgent one, a snoozed one, or one a meeting or fullscreen app pushed back off the screen.
    struct Held: Equatable {
        var suggestion: Suggestion
        var notBefore: Date?
        /// Run the whole policy again when it wakes, as for a snooze; a parked pill was already judged and only waits to be shown.
        var rescore: Bool
        var notify: Bool
    }

    /// The one suggestion on show, with `queue` behind it.
    public private(set) var current: Suggestion?
    public private(set) var queue: [Suggestion] = []
    /// Held for "brief me", best first. Bounded by `briefLimit` and `briefTTL`.
    public private(set) var briefQueue: [Suggestion] = []
    /// The card is open rather than the compact pill.
    public private(set) var isExpanded = false
    @ObservationIgnored private(set) var held: [Held] = []

    /// Set by the app: a nudge also goes out as a notification, and a withdrawn one's banner comes down.
    @ObservationIgnored public var onNotify: ((Suggestion) -> Void)?
    @ObservationIgnored public var onRetract: ((String) -> Void)?
    /// Called once a suggestion has passed the policy and joined the pill or its queue, so a voice can read it out.
    @ObservationIgnored public var onShown: ((Suggestion) -> Void)?

    @ObservationIgnored private let settings: @MainActor () -> ProactiveSettings
    /// Set by the app once the notch, meetings and chat exist.
    @ObservationIgnored public var environment: ProactiveEnvironment
    @ObservationIgnored private let store: ProactiveStore
    @ObservationIgnored private let log: ProactiveLog
    @ObservationIgnored private var state: ProactiveState
    @ObservationIgnored private var handlers: [String: Handler] = [:]
    @ObservationIgnored private var shownAt: Date?
    @ObservationIgnored private var queuedAt: [String: Date] = [:]
    @ObservationIgnored private let launched: Date
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var napping: Task<Void, Never>?

    /// How long a non-urgent pill stays on the notch unanswered before it goes to the held list.
    static let displayTTL: TimeInterval = 600
    static let snooze: TimeInterval = 4 * 3_600
    static let urgentSnooze: TimeInterval = 1_200
    static let queueLimit = 5
    static let briefLimit = 20
    static let briefTTL: TimeInterval = 24 * 3_600
    static let deliveredMemory: TimeInterval = 7 * 24 * 3_600

    /// `home` nil keeps state and log in memory only.
    public init(home: RickHome?, settings: @escaping @MainActor () -> ProactiveSettings, environment: ProactiveEnvironment = ProactiveEnvironment()) {
        self.settings = settings
        self.environment = environment
        store = ProactiveStore(url: home?.proactive.appendingPathComponent("state.json"))
        log = ProactiveLog(url: home?.proactive.appendingPathComponent("history.jsonl"))
        state = store.load()
        launched = environment.now()
    }

    // MARK: - Producers

    public var isEnabled: Bool { settings().enabled }
    /// Suggestions behind the one on show.
    public var more: Int { queue.count }
    public var history: [ProactiveLogEntry] { log.entries }
    /// What "Never for this" has blocked, for Settings to show and reset.
    public var neverCount: Int { state.blocks.filter { $0.until == nil }.count }

    /// Offers a suggestion and says what became of it. `perform` is called with the id of whichever action the person picks and runs the work (for "Do it now?", drafting for the person to send).
    /// Submitting an id that is already waiting refreshes it in place. Never blocks, and never shows anything itself.
    @discardableResult
    public func submit(_ suggestion: Suggestion, perform: Handler? = nil) -> ProactiveDecision {
        defer { rearm() }
        if let perform { handlers[suggestion.id] = perform }
        if refresh(suggestion) { return .silent(.duplicate) }
        let decision = ProactivePolicy.decide(suggestion, snapshot(for: suggestion))
        record(suggestion, decision)
        apply(decision, to: suggestion)
        return decision
    }

    /// The producer no longer thinks this is worth saying.
    public func withdraw(id: String) { end(id, response: "withdrawn") }

    /// Everything held, best first, which is dropped with its handlers. Used to discard the queue when nudges are turned off; a brief reads `briefQueue` and calls `release` for what it showed.
    public func takeBriefQueue() -> [Suggestion] {
        defer { for item in briefQueue { handlers[item.id] = nil }; (briefQueue, queuedAt) = ([], [:]) }
        return briefQueue
    }

    /// Drops the held items a brief has shown, and only those: one that arrived while the brief was being built stays. O(n).
    public func release(_ shown: [Suggestion]) {
        let ids = Set(shown.map(\.id))
        briefQueue.removeAll { ids.contains($0.id) }
        for id in ids { (handlers[id], queuedAt[id]) = (nil, nil) }
    }

    // MARK: - The person

    public func expand() { if current != nil { isExpanded = true } }
    public func collapse() { isExpanded = false }

    /// Brings a waiting suggestion to the front and opens its card, for a tap on its notification.
    public func present(id: String) {
        if current?.id != id, let at = queue.firstIndex(where: { $0.id == id }) {
            let chosen = queue.remove(at: at)
            if let shown = current { queue.insert(shown, at: 0) }
            (current, shownAt) = (chosen, environment.now())
        }
        expand()
    }

    /// The suggestion's primary button, for a notification's Yes.
    public func performPrimary(on id: String) async {
        if let action = find(id)?.primary { await perform(action.id, on: id) }
    }

    /// The person picked one of a suggestion's own buttons, a notification's or a card row's. It ends the suggestion unless the button keeps the card open.
    public func perform(_ actionID: String, on id: String) async {
        guard let suggestion = find(id), let action = actions(of: suggestion).first(where: { $0.id == actionID }) else { return }
        let handler = handlers[id]
        if !action.keepsOpen {
            switch action.role {
            case .primary: end(id, response: "accepted:\(actionID)", streak: .reset)
            case .secondary: end(id, response: "chosen:\(actionID)")
            case .dismiss: end(id, response: "dismissed:\(actionID)", streak: .grow)
            }
        } else { log.record(suggestion, at: environment.now(), response: "chosen:\(actionID)") }
        await handler?(actionID)
    }

    /// Snoozes it: it comes back after a few hours if it still matters.
    public func notNow(id: String) {
        guard let suggestion = find(id) else { return }
        let until = environment.now().addingTimeInterval(suggestion.urgency == .urgent ? Self.urgentSnooze : Self.snooze)
        setBlock(.init(key: id, isPattern: false, until: until))
        state.delivered[id] = nil
        end(id, response: "notNow", streak: .grow, keepHandler: true)
        held.append(Held(suggestion: suggestion, notBefore: until, rescore: true, notify: false))
        save()
        rearm()
    }

    /// Blocks this id, and its pattern when it has one, for good.
    public func neverForThis(id: String) {
        guard let suggestion = find(id) else { return }
        setBlock(.init(key: id, isPattern: false, until: nil))
        if let pattern = suggestion.pattern {
            setBlock(.init(key: pattern, isPattern: true, until: nil))
            for other in ([current].compactMap { $0 } + queue + briefQueue + held.map(\.suggestion)) where other.pattern == pattern && other.id != id { end(other.id, response: "never") }
        }
        end(id, response: "never", streak: .grow)
    }

    /// Forgets every "Never for this" and snooze, so those suggestions may come back.
    public func forgetBlocks() {
        state.blocks = []
        save()
    }

    /// Stop Everything: pending pills, parked and waiting items and banners go. Nothing is blocked and no dismissal is counted.
    /// A reminder the person set stays, because it is theirs to finish or snooze.
    public func clearPending() {
        defer { rearm() }
        let everything = [current].compactMap { $0 } + queue + held.map(\.suggestion)
        for item in everything where item.kind != .reminder { retract(item.id); handlers[item.id] = nil; log.record(item, at: environment.now(), response: "cleared") }
        let kept = ([current].compactMap { $0 } + queue).filter { $0.kind == .reminder }
        if current?.kind != .reminder { (isExpanded, shownAt) = (false, kept.isEmpty ? nil : environment.now()) }
        (current, queue) = (kept.first, Array(kept.dropFirst()))
        held.removeAll { $0.suggestion.kind != .reminder }
    }

    // MARK: - Time

    /// Re-judges what waits: drops what expired, sends an unanswered pill to the held list, parks what a meeting or fullscreen app pushed off the screen,
    /// and shows what the next allowed moment lets through. Called on a timer and whenever the world or the settings change.
    public func tick() {
        defer { rearm() }
        guard settings().enabled else {
            if current != nil || !queue.isEmpty || !held.isEmpty || !briefQueue.isEmpty { clearPending(); _ = takeBriefQueue(); sweepExpired(environment.now()) }
            return
        }
        let now = environment.now()
        sweepExpired(now)
        if let shown = current, shown.urgency != .urgent, !isExpanded, let at = shownAt, now.timeIntervalSince(at) >= Self.displayTTL {
            end(shown.id, response: "ignored")
            enqueueForBrief(shown)
        }
        guard current != nil || !held.isEmpty else { return }
        let blockers = blockers()
        if blockers.contains(where: { $0 != .notchOpen && $0 != .typing }), current != nil {
            for item in [current].compactMap({ $0 }) + queue { held.append(Held(suggestion: item, notBefore: nil, rescore: false, notify: false)) }
            (current, queue, isExpanded, shownAt) = (nil, [], false, nil)
        }
        let due = held.filter { ($0.notBefore ?? .distantPast) <= now }
        guard !due.isEmpty else { return }
        held.removeAll { held in due.contains(held) }
        for item in due.sorted(by: { $0.suggestion.urgency > $1.suggestion.urgency }) {
            if item.rescore {
                let decision = ProactivePolicy.decide(item.suggestion, snapshot(for: item.suggestion))
                if decision.outcome != .deferred { record(item.suggestion, decision) }
                apply(decision, to: item.suggestion)
            } else if blockers.isEmpty { admit(item.suggestion, notify: false, counted: false) }
            else { held.append(item) }
        }
    }

    /// Ticks until `stop()`; the app starts it once. While anything is on show or parked it ticks every `interval`, because a meeting, Focus or fullscreen app can change under it;
    /// otherwise it sleeps until the next expiry or snooze, and with nothing pending until a mutator wakes it.
    public func start(every interval: Duration = .seconds(15)) {
        guard ticker == nil else { return }
        ticker = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let nap = self?.beginNap(interval) else { return }
                await nap.value
                guard let self else { return }
                if napping == nap { napping = nil }
                if !nap.isCancelled { tick() }
            }
        }
    }

    private func beginNap(_ interval: Duration) -> Task<Void, Never> {
        let duration = untilNextTick(interval)
        let nap = Task { _ = try? await Task.sleep(for: duration, tolerance: interval / 3) }
        napping = nap
        return nap
    }

    public func stop() { ticker?.cancel(); ticker = nil; napping?.cancel(); napping = nil }

    /// Ends the current sleep without a tick, so the next one is planned from what changed. No-op while the loop is not asleep.
    private func rearm() {
        napping?.cancel()
    }

    /// A pending deadline sleeps an hour at most, so a changed clock is noticed.
    private func untilNextTick(_ interval: Duration) -> Duration {
        let pending = current != nil || !queue.isEmpty || !held.isEmpty || !briefQueue.isEmpty
        guard pending else { return .seconds(3_600 * 24 * 365) }
        let now = environment.now()
        guard settings().enabled, current == nil, queue.isEmpty, !held.contains(where: { ($0.notBefore ?? .distantPast) <= now }) else { return interval }
        let expiries = (briefQueue + held.map(\.suggestion)).compactMap(\.expires)
        let briefs = briefQueue.compactMap { queuedAt[$0.id] }.map { $0.addingTimeInterval(Self.briefTTL) }
        let next = (expiries + briefs + held.compactMap(\.notBefore)).min()
        guard let next, next > now else { return interval }
        return .seconds(min(next.timeIntervalSince(now), 3_600))
    }

    // MARK: - Decisions

    private func apply(_ decision: ProactiveDecision, to s: Suggestion) {
        switch decision.outcome {
        case .silent: handlers[s.id] = nil
        case .briefOnly: enqueueForBrief(s)
        case .deferred:
            let until: Date? = if case .snoozed(let date)? = blockStatus(for: s, at: environment.now()) { date } else { nil }
            held.removeAll { $0.suggestion.id == s.id }
            held.append(Held(suggestion: s, notBefore: until, rescore: true, notify: false))
        case .pill: admit(s, notify: false)
        case .pillAndNotification: admit(s, notify: true)
        }
    }

    private func admit(_ s: Suggestion, notify: Bool, counted: Bool = true) {
        defer { rearm() }
        let now = environment.now()
        if counted {
            if s.urgency != .urgent { state.usedToday = used(at: now) + 1; state.usageDay = environment.calendar.startOfDay(for: now) }
            state.shown[s.kind.rawValue] = now
            state.lastShown = now
            state.delivered[s.id] = now
            save()
        }
        if let shown = current, s.urgency > shown.urgency, !isExpanded {
            queue.insert(shown, at: 0)
            current = s
            shownAt = now
        } else if current == nil {
            current = s
            shownAt = now
            isExpanded = false
        } else {
            queue.insert(s, at: queue.firstIndex { $0.urgency < s.urgency } ?? queue.endIndex)
        }
        if queue.count > Self.queueLimit, let spilled = queue.popLast() { enqueueForBrief(spilled) }
        if notify { onNotify?(s) }
        onShown?(s)
    }

    private func enqueueForBrief(_ s: Suggestion) {
        defer { rearm() }
        briefQueue.removeAll { $0.id == s.id }
        briefQueue.append(s)
        queuedAt[s.id] = environment.now()
        briefQueue.sort { ($0.urgency, $0.confidence) > ($1.urgency, $1.confidence) }
        if briefQueue.count > Self.briefLimit, let spilled = briefQueue.popLast() { (handlers[spilled.id], queuedAt[spilled.id]) = (nil, nil) }
    }

    private enum Streak { case keep, grow, reset }

    /// Takes `id` off the screen and out of every queue, brings the next in, and records how it ended.
    private func end(_ id: String, response: String, streak: Streak = .keep, keepHandler: Bool = false) {
        guard let suggestion = find(id) else { return }
        defer { rearm() }
        log.record(suggestion, at: environment.now(), response: response)
        switch streak {
        case .keep: break
        case .grow:
            let now = environment.now()
            let alive = state.streaks[suggestion.kind.rawValue].flatMap { now.timeIntervalSince($0.last) < ProactivePolicy.streakMemory ? $0.count : nil } ?? 0
            state.streaks[suggestion.kind.rawValue] = .init(count: alive + 1, last: now)
        case .reset: state.streaks[suggestion.kind.rawValue] = nil
        }
        retract(id)
        if !keepHandler { handlers[id] = nil }
        briefQueue.removeAll { $0.id == id }
        queuedAt[id] = nil
        held.removeAll { $0.suggestion.id == id }
        queue.removeAll { $0.id == id }
        if current?.id == id {
            current = queue.isEmpty ? nil : queue.removeFirst()
            shownAt = current == nil ? nil : environment.now()
            isExpanded = false
        }
        save()
    }

    private func retract(_ id: String) { onRetract?(id) }

    /// Replaces a waiting suggestion's content without moving it or counting it again.
    private func refresh(_ s: Suggestion) -> Bool {
        if current?.id == s.id { current = s; return true }
        if let at = queue.firstIndex(where: { $0.id == s.id }) { queue[at] = s; return true }
        if let at = briefQueue.firstIndex(where: { $0.id == s.id }) { briefQueue[at] = s; return true }
        if let at = held.firstIndex(where: { $0.suggestion.id == s.id }) { held[at].suggestion = s; return true }
        return false
    }

    private func sweepExpired(_ now: Date) {
        let lapsed = ([current].compactMap { $0 } + queue + briefQueue + held.map(\.suggestion)).filter { ($0.expires ?? .distantFuture) <= now }
        for item in lapsed {
            end(item.id, response: "expired")
            if item.kind == .reminder { onNotify?(item) }
        }
        for item in briefQueue where queuedAt[item.id].map({ now.timeIntervalSince($0) >= Self.briefTTL }) ?? false {
            end(item.id, response: "expired")
            if item.kind == .reminder { onNotify?(item) }
        }
    }

    private func find(_ id: String) -> Suggestion? {
        if current?.id == id { return current }
        return queue.first { $0.id == id } ?? briefQueue.first { $0.id == id } ?? held.first { $0.suggestion.id == id }?.suggestion
    }

    private func actions(of s: Suggestion) -> [Suggestion.Action] {
        s.actions + (s.card?.sections.flatMap { $0.rows.flatMap(\.actions) } ?? [])
    }

    private func record(_ s: Suggestion, _ decision: ProactiveDecision) {
        guard decision.reason != .duplicate, decision.reason != .off else { return }
        log.record(s, at: environment.now(), decision: decision.outcome.rawValue, reason: decision.reason.rawValue)
    }

    // MARK: - The world

    /// Why background work that nobody asked for right now may not start: quiet hours, or a moment the person is busy (a meeting, a full screen, Focus, typing). Nil when it may. It shows nothing and counts against no budget.
    public enum WorkHold: Sendable { case quietHours, busy }

    public func workHold() -> WorkHold? {
        if settings().isQuiet(at: environment.now(), calendar: environment.calendar) { return .quietHours }
        return blockers().contains { $0 != .notchOpen } ? .busy : nil
    }

    private func blockers() -> [ProactiveSuppression] {
        var found: [ProactiveSuppression] = []
        if environment.inMeeting() { found.append(.meeting) }
        if environment.fullscreen() { found.append(.fullscreen) }
        if settings().respectFocus, environment.focus() { found.append(.focus) }
        if environment.notchOpen() { found.append(.notchOpen) }
        if environment.typing() { found.append(.typing) }
        return found
    }

    private func used(at now: Date) -> Int {
        state.usageDay == environment.calendar.startOfDay(for: now) ? state.usedToday : 0
    }

    private func blockStatus(for s: Suggestion, at now: Date) -> ProactivePolicy.Block? {
        var snooze: Date?
        for block in state.blocks where block.key == s.id || (block.isPattern && block.key == s.pattern) {
            guard let until = block.until else { return .never }
            if until > now { snooze = max(snooze ?? until, until) }
        }
        return snooze.map { .snoozed(until: $0) }
    }

    private func setBlock(_ block: ProactiveState.Block) {
        state.blocks.removeAll { $0.key == block.key && $0.isPattern == block.isPattern }
        state.blocks.append(block)
    }

    private func snapshot(for s: Suggestion) -> ProactivePolicy.Snapshot {
        let now = environment.now()
        let streak = state.streaks[s.kind.rawValue].flatMap { now.timeIntervalSince($0.last) < ProactivePolicy.streakMemory ? $0.count : nil } ?? 0
        return ProactivePolicy.Snapshot(now: now, settings: settings(), calendar: environment.calendar, blockers: blockers(), sinceLaunch: now.timeIntervalSince(launched),
                                        usedToday: used(at: now), lastOfKind: state.shown[s.kind.rawValue], lastAny: state.lastShown, streak: streak,
                                        block: blockStatus(for: s, at: now), deliveredAt: state.delivered[s.id], pillVisible: environment.pillVisible())
    }

    private func save() {
        let now = environment.now()
        state.blocks.removeAll { ($0.until ?? .distantFuture) <= now }
        state.delivered = state.delivered.filter { now.timeIntervalSince($0.value) < Self.deliveredMemory }
        store.save(state)
    }
}
