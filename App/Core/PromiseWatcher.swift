import Foundation
import RHome
import RMeetings
import RSources
import RStore

/// Offers a reminder for what the person committed to: from their own words in a chat, the texts they sent in Messages and the action items of a meeting that are theirs.
/// Every source reduces to a grounded `PromiseCandidate`; the same commitment seen twice is offered once; a reminder already in Rick's list is never offered again.
/// Yes puts it in Rick's own list. The chat words stay on this Mac.
@MainActor
final class PromiseWatcher {
    static let yesAction = "yes", changeAction = "change", goalAction = "goal"
    static let quoteLimit = 160, whatLimit = 80
    private static let offeredLimit = 200

    private let center: ProactiveCenter
    private let routines: RoutineStore
    private let goals: GoalStore?
    private let isOn: @MainActor () -> Bool
    private let openRoutines: @MainActor () -> Void
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private var offered: [PromiseCandidate] = []
    private var ids: [String] = []
    private var chatTask: Task<Void, Never>?

    init(center: ProactiveCenter, routines: RoutineStore, goals: GoalStore? = nil, isOn: @escaping @MainActor () -> Bool, openRoutines: @escaping @MainActor () -> Void,
         now: @escaping @Sendable () -> Date = { Date() }, calendar: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent }) {
        self.center = center; self.routines = routines; self.goals = goals; self.isOn = isOn; self.openRoutines = openRoutines; self.now = now; self.calendar = calendar
    }

    // MARK: - Sources

    /// Ends the chat watch and takes back what it offered.
    func stop() {
        chatTask?.cancel()
        chatTask = nil
        for id in ids { center.withdraw(id: id) }
        (offered, ids) = ([], [])
    }

    /// After a chat turn: the person's own words, read by the selected model, or by patterns when none is selected or it cannot answer.
    func considerChat(words: String, chatID: String) {
        let (at, calendar) = (now(), calendar())
        guard isOn(), PromiseSpotter.mayCommit(words, now: at, calendar: calendar) else { return }
        chatTask = Task { [weak self] in
            let model = await PromiseSpotter.extract(from: words)
            let found = model ?? PromiseSpotter.heuristic(from: words, now: at, calendar: calendar)
            let confidence = model == nil ? PromiseSpotter.patternConfidence : PromiseSpotter.modelConfidence
            guard let self, !Task.isCancelled else { return }
            await offer(PromiseSpotter.candidates(found, from: words, chatID: chatID, confidence: confidence, now: at, calendar: calendar))
        }
    }

    /// Texts the person sent in Messages, read by patterns alone so nothing leaves the Mac. Each is read as of the moment it was sent, so "tomorrow" means the day after it was sent.
    func considerTexts(_ texts: [AttentionOutgoing]) async {
        guard isOn() else { return }
        let calendar = calendar()
        var found: [PromiseCandidate] = []
        for text in texts where PromiseSpotter.mayCommit(text.text, now: text.at, calendar: calendar) {
            found += PromiseSpotter.candidates(PromiseSpotter.heuristic(from: text.text, now: text.at, calendar: calendar), from: text.text, chatID: nil, source: .messages, confidence: PromiseSpotter.patternConfidence, now: text.at, calendar: calendar)
        }
        await offer(found)
    }

    /// When a meeting's write-up is done: the action items that are the person's own.
    func considerMeeting(id: String, title: String, ended: Date?, items: [MeetingActionItem]) async {
        await offer(Self.candidates(meeting: id, title: title, ended: ended, items: items, now: now(), calendar: calendar()))
    }

    // MARK: - Offering

    /// Offers what is new: not seen already, not due, and not already in Rick's reminders. O(n * (offered + live reminders)).
    func offer(_ found: [PromiseCandidate]) async {
        guard isOn() else { return }
        let (now, calendar) = (now(), calendar())
        let fresh = Promises.unique(found.filter { item in !offered.contains { Promises.same($0.what, due: $0.due, item.what, due: item.due, calendar: calendar) } }, now: now, calendar: calendar)
        guard !fresh.isEmpty else { return }
        offered += fresh
        if offered.count > Self.offeredLimit { offered.removeFirst(offered.count - Self.offeredLimit) }
        let live = ((try? await routines.soonest(limit: 500)) ?? []).filter { $0.action == .remind }
        guard !Task.isCancelled else { return }
        for item in fresh where !live.contains(where: { routine in routine.dueAt.map { Promises.same(routine.name, due: $0, item.what, due: item.due, calendar: calendar) } ?? false }) {
            let suggestion = Self.suggestion(for: item, now: now, calendar: calendar)
            ids.append(suggestion.id)
            if ids.count > Self.offeredLimit { ids.removeFirst() }
            center.submit(suggestion) { [weak self] action in
                if action == Self.goalAction { await self?.makeGoal(item) } else { await self?.accept(item, thenOpen: action == Self.changeAction) }
            }
        }
    }

    /// Yes: the reminder goes into Rick's list with the quote as its reason and the places it came from. Change time makes it and opens the list,
    /// where it can be snoozed or edited to another time.
    func accept(_ item: PromiseCandidate, thenOpen: Bool) async {
        do {
            // A promise answered after its time came due is a reminder due now.
            let at = now()
            _ = try await routines.add(RoutineDraft(name: Self.line(item.what, limit: RoutineStore.maxTitle), prompt: item.quote, schedule: .once(max(item.due, at.addingTimeInterval(1))), action: .remind, chatID: item.chatID, meetingID: item.meetingID), now: at)
            if thenOpen { openRoutines() }
        } catch { RickLog.error("A reminder for a promise could not be saved: \(error.localizedDescription)") }
    }

    /// Make a goal: the commitment becomes a goal due when it was promised, with the promise's id kept so the source is known. No reminder is added.
    func makeGoal(_ item: PromiseCandidate) async {
        do { _ = try await goals?.create(GoalDraft(title: Self.line(item.what, limit: GoalStore.maxTitle - 1), why: item.quote, targetAt: item.due, links: [Promises.id(item, calendar: calendar())]), now: now()) }
        catch { RickLog.error("A goal for a promise could not be saved: \(error.localizedDescription)") }
    }

    // MARK: - Mapping

    /// The meeting's open action items that are the person's. A due day, or a time in the words, is needed; the meeting's own end is when "Friday" was said.
    static func candidates(meeting id: String, title: String, ended: Date?, items: [MeetingActionItem], now: Date, calendar: Calendar) -> [PromiseCandidate] {
        items.filter { $0.owner == .me && $0.status == .open }.compactMap { item in
            moment(of: item, ended: ended, now: now, calendar: calendar).map { PromiseCandidate(what: item.text, quote: item.text, due: $0, source: .meeting, confidence: 0.8, origin: title, meetingID: id) }
        }
    }

    /// When an action item is due: its due day, or a time its words name, read from the end of the meeting. Nil when it names none.
    static func moment(of item: MeetingActionItem, ended: Date?, now: Date, calendar: Calendar) -> Date? {
        day(item.due, in: calendar).flatMap { PromiseTime.moment(on: $0, now: now, calendar: calendar) } ?? PromiseTime.when(in: item.text, now: ended ?? now, calendar: calendar)
    }

    /// An ISO calendar day as the start of that day in `calendar`.
    static func day(_ iso: String?, in calendar: Calendar) -> Date? {
        iso.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()) }
    }

    static func suggestion(for item: PromiseCandidate, now: Date, calendar: Calendar) -> Suggestion {
        let when = whenText(item.due, now: now, calendar: calendar), what = line(item.what, limit: whatLimit), quote = line(item.quote, limit: quoteLimit)
        let detail = switch item.source {
        case .chat: String(localized: "You said: “\(quote)”")
        case .messages: String(localized: "You texted: “\(quote)”")
        case .meeting: String(localized: "From the meeting “\(item.origin)”: “\(quote)”")
        }
        return Suggestion(id: Promises.id(item, calendar: calendar), kind: .promise, urgency: Promises.urgency(due: item.due, now: now), confidence: item.confidence,
                          title: String(localized: "Remind you \(when): \(what)?"), detail: detail,
                          links: .init(chatId: item.chatID, meetingId: item.meetingID), expires: Promises.expiry(due: item.due, now: now),
                          actions: [.init(id: yesAction, label: String(localized: "Yes"), role: .primary), .init(id: changeAction, label: String(localized: "Change time")),
                                    .init(id: goalAction, label: String(localized: "Make a goal", comment: "Button on a suggestion that offers a reminder for something the person promised"))])
    }

    /// The day (left out for today, a weekday within a week, a date after that) and the time, in the person's own format, such as `Fri 10:00 AM`.
    static func whenText(_ due: Date, now: Date, calendar: Calendar) -> String {
        let style = Date.FormatStyle(locale: calendar.locale ?? .autoupdatingCurrent, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(due, inSameDayAs: now) { return due.formatted(style.hour().minute()) }
        let near = due.timeIntervalSince(now) < 6 * 86_400
        return due.formatted(near ? style.weekday(.abbreviated).hour().minute() : style.month(.abbreviated).day().hour().minute())
    }

    /// One line, cut to `limit` characters.
    static func line(_ text: String, limit: Int) -> String {
        let one = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return one.count > limit ? String(one.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…" : one
    }
}
