import Foundation
import RHome
import RSources
import RStore

/// Offers a reminder for what the person committed to: from their own words in a chat and the texts they sent in Messages.
/// Every source reduces to a grounded `PromiseCandidate`; the same commitment seen twice is offered once; a reminder already in Rick's list is never offered again.
/// Yes puts it in Rick's own list. The chat words stay on this Mac.
@MainActor
final class PromiseWatcher {
    static let yesAction = "yes", changeAction = "change"
    static let quoteLimit = 160, whatLimit = 80, titleLimit = 200
    private static let offeredLimit = 200

    private let center: ProactiveCenter
    private let agenda: AgendaStore
    private let isOn: @MainActor () -> Bool
    private let openActivity: @MainActor () -> Void
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private var offered: [PromiseCandidate] = []
    private var ids: [String] = []
    private var chatTask: Task<Void, Never>?

    init(center: ProactiveCenter, agenda: AgendaStore, isOn: @escaping @MainActor () -> Bool, openActivity: @escaping @MainActor () -> Void,
         now: @escaping @Sendable () -> Date = { Date() }, calendar: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent }) {
        self.center = center; self.agenda = agenda; self.isOn = isOn; self.openActivity = openActivity; self.now = now; self.calendar = calendar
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

    // MARK: - Offering

    /// Offers what is new: not seen already, not due, and not already in Rick's reminders. O(n * (offered + live reminders)).
    func offer(_ found: [PromiseCandidate]) async {
        guard isOn() else { return }
        let (now, calendar) = (now(), calendar())
        let fresh = Promises.unique(found.filter { item in !offered.contains { Promises.same($0.what, due: $0.due, item.what, due: item.due, calendar: calendar) } }, now: now, calendar: calendar)
        guard !fresh.isEmpty else { return }
        offered += fresh
        if offered.count > Self.offeredLimit { offered.removeFirst(offered.count - Self.offeredLimit) }
        let live = (try? await agenda.list([.reminder])) ?? []
        guard !Task.isCancelled else { return }
        for item in fresh where !live.contains(where: { reminder in (reminder.notifiedAt ?? reminder.nextAt).map { Promises.same(reminder.title, due: $0, item.what, due: item.due, calendar: calendar) } ?? false }) {
            let suggestion = Self.suggestion(for: item, now: now, calendar: calendar)
            ids.append(suggestion.id)
            if ids.count > Self.offeredLimit { ids.removeFirst() }
            center.submit(suggestion) { [weak self] action in await self?.accept(item, thenOpen: action == Self.changeAction) }
        }
    }

    /// Yes: the reminder goes into Rick's list with the quote as its reason and the places it came from. Change time makes it and opens the list,
    /// where it can be snoozed or edited to another time.
    func accept(_ item: PromiseCandidate, thenOpen: Bool) async {
        do {
            // A promise answered after its time came due is a reminder due now.
            let at = now()
            _ = try await agenda.add(AgendaDraft(kind: .reminder, title: Self.line(item.what, limit: Self.titleLimit), note: item.quote, cadence: .once(max(item.due, at.addingTimeInterval(1))), chatID: item.chatID), now: at)
            if thenOpen { openActivity() }
        } catch { RickLog.error("A reminder for a promise could not be saved: \(error.localizedDescription)") }
    }

    // MARK: - Mapping

    static func suggestion(for item: PromiseCandidate, now: Date, calendar: Calendar) -> Suggestion {
        let when = whenText(item.due, now: now, calendar: calendar), what = line(item.what, limit: whatLimit), quote = line(item.quote, limit: quoteLimit)
        let detail = switch item.source {
        case .chat: String(localized: "You said: “\(quote)”")
        case .messages: String(localized: "You texted: “\(quote)”")
        }
        return Suggestion(id: Promises.id(item, calendar: calendar), kind: .promise, urgency: Promises.urgency(due: item.due, now: now), confidence: item.confidence,
                          title: String(localized: "Remind you \(when): \(what)?"), detail: detail,
                          links: .init(chatId: item.chatID), expires: Promises.expiry(due: item.due, now: now),
                          actions: [.init(id: yesAction, label: String(localized: "Yes"), role: .primary), .init(id: changeAction, label: String(localized: "Change time"))])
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
