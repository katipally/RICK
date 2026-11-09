import Foundation

/// Decides when the morning and end-of-day briefs are due and hands each, once a day, to the nudge engine as a `.brief` suggestion. It owns no timer: the app calls `evaluate`
/// on an unlock, a wake, a clock or zone change, a launch and a slow tick, so a Mac that slept through the time, or an app opened late, is covered by the next call.
@MainActor
public final class BriefScheduler {
    public typealias Perform = @MainActor @Sendable (_ action: BriefAction, _ brief: Brief) async -> Void

    struct Entry: Codable, Equatable {
        var day: String
        var at: Date
    }

    /// A brief of one kind is not repeated within this, even when a changed time zone makes it a new calendar day.
    static let minGap: TimeInterval = 12 * 3_600
    /// An empty brief is read again no sooner than this, so a quiet unlock costs nothing and a loose end that turns up later is still caught.
    static let retryEmpty: TimeInterval = 1_800

    /// The card on show, so a row's Done can take itself off it.
    @MainActor private final class Posted {
        var suggestion: Suggestion
        var brief: Brief
        init(_ suggestion: Suggestion, _ brief: Brief) { self.suggestion = suggestion; self.brief = brief }
    }

    private let center: ProactiveCenter
    private let builder: BriefBuilder
    private let settings: @MainActor () -> ProactiveSettings
    private let url: URL?
    private let now: @MainActor () -> Date
    private let calendar: @MainActor () -> Calendar
    private let isAvailable: @MainActor () -> Bool
    private let perform: Perform
    private var done: [BriefKind: Entry]
    private var retryAt: [BriefKind: Date] = [:]
    private var running = false

    /// `url` nil keeps the once-a-day record in memory. `isAvailable` is false while the Mac sleeps or the screen is locked; an unlock skips it.
    public init(center: ProactiveCenter, builder: BriefBuilder, settings: @escaping @MainActor () -> ProactiveSettings, url: URL?, now: @escaping @MainActor () -> Date = { .now },
                calendar: @escaping @MainActor () -> Calendar = { .autoupdatingCurrent }, isAvailable: @escaping @MainActor () -> Bool = { true }, perform: @escaping Perform) {
        self.center = center; self.builder = builder; self.settings = settings; self.url = url; self.now = now; self.calendar = calendar; self.isAvailable = isAvailable; self.perform = perform
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stored = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? decoder.decode([String: Entry].self, from: $0) } ?? [:]
        done = Dictionary(uniqueKeysWithValues: stored.compactMap { key, entry in BriefKind(rawValue: key).map { ($0, entry) } })
    }

    /// Posts the brief that is due, if any, and says which. Safe to call as often as the world changes: it reads nothing until a brief is due, and never posts a kind twice in a day.
    @discardableResult
    public func evaluate(unlocked: Bool = false) async -> BriefKind? {
        guard !running, canPost(), unlocked || isAvailable(), let kind = [BriefKind.evening, .morning].first(where: isDue) else { return nil }
        running = true
        defer { running = false }
        let at = now()
        let gathered = await builder.gather(kind, now: at)
        guard canPost(), isDue(kind) else { return nil }
        let brief = builder.build(gathered, queued: center.briefQueue)
        guard brief.hasContent else {
            retryAt[kind] = at.addingTimeInterval(Self.retryEmpty)
            return nil
        }
        _ = center.takeBriefQueue()
        post(brief, at: at)
        return kind
    }

    // MARK: - Rules

    private func canPost() -> Bool { settings().enabled && settings().brief }

    /// The kind's switch is on, its time has passed today, it has not been posted today or in the last 12 hours, and it is not the morning brief after the evening one's time.
    private func isDue(_ kind: BriefKind) -> Bool {
        let s = settings(), at = now(), calendar = calendar()
        guard kind == .morning ? s.morningBrief : s.eveningBrief else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: at)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        guard minute >= (kind == .morning ? s.morningBriefMinute : s.eveningBriefMinute) else { return false }
        if kind == .morning, s.eveningBriefMinute > s.morningBriefMinute, minute >= s.eveningBriefMinute { return false }
        if let last = done[kind], last.day == Self.day(at, calendar) || (0..<Self.minGap).contains(at.timeIntervalSince(last.at)) { return false }
        return retryAt[kind].map { at >= $0 } ?? true
    }

    static func day(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    // MARK: - Posting

    private func post(_ brief: Brief, at: Date) {
        let calendar = calendar()
        let day = Self.day(at, calendar)
        let remind = brief.leftovers.isEmpty ? [] : [Suggestion.Action(id: BriefAction.remindTomorrow.id, label: String(localized: "Remind me tomorrow"))]
        let suggestion = Suggestion(id: "brief.\(brief.kind.rawValue).\(day)", kind: .brief, urgency: .normal, confidence: 1, title: brief.title,
                                    expires: calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: at)), audience: .needsYou, actions: remind,
                                    pattern: "brief:\(brief.kind.rawValue)", card: brief.card)
        done[brief.kind] = Entry(day: day, at: at)
        save()
        let posted = Posted(suggestion, brief)
        center.submit(suggestion) { [weak self] id in await self?.answer(id, posted) }
    }

    private func answer(_ id: String, _ posted: Posted) async {
        guard let action = BriefAction(id: id) else { return }
        await perform(action, posted.brief)
        guard case .done(let reminder) = action else { return }
        posted.brief = builder.removing(row: "reminder.\(reminder)", from: posted.brief, now: now())
        if posted.brief.hasContent {
            (posted.suggestion.card, posted.suggestion.title) = (posted.brief.card, posted.brief.title)
            center.submit(posted.suggestion)
        } else { center.withdraw(id: posted.suggestion.id) }
    }

    private func save() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(Dictionary(uniqueKeysWithValues: done.map { ($0.key.rawValue, $0.value) })).write(to: url, options: .atomic)
        } catch { RickLog.error("Could not save the brief record: \(error.localizedDescription)") }
    }
}

extension BriefBuilder {
    /// The brief without one row, such as a reminder just marked done, with the count and title following. A row that is not there changes nothing.
    public func removing(row id: String, from brief: Brief, now: Date) -> Brief {
        var next = brief
        let sections = brief.card.sections.map { SuggestionCard.Section(id: $0.id, title: $0.title, rows: $0.rows.filter { $0.id != id }) }
        guard sections.map(\.rows.count) != brief.card.sections.map(\.rows.count) else { return brief }
        next.card = SuggestionCard(sections: sections.filter { !$0.rows.isEmpty })
        next.count = max(brief.count - 1, 0)
        next.title = title(brief.kind, count: next.count, now: now)
        return next
    }
}
