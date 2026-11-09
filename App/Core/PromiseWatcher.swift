import Foundation
import RHome
import RMeetings
import RStore
import RTimeline

/// Offers a reminder for what the person committed to: from the screen (the digest), from their own words in a chat, and from the action items of a meeting that are theirs.
/// Every source reduces to a grounded `PromiseCandidate`; the same commitment seen twice is offered once; a reminder already in Rick's list is never offered again.
/// Yes puts it in Rick's own list. Nothing here reads the screen with a cloud model: the digest is on-device, and the chat words stay on this Mac.
@MainActor
final class PromiseWatcher {
    static let yesAction = "yes", changeAction = "change"
    static let quoteLimit = 160, whatLimit = 80
    private static let offeredLimit = 200

    private let center: ProactiveCenter
    private let reminders: ReminderStore
    private let isOn: @MainActor () -> Bool
    private let openReminders: @MainActor () -> Void
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private var offered: [PromiseCandidate] = []
    private var ids: [String] = []
    private var digestTasks: [Task<Void, Never>] = []
    private var chatTask: Task<Void, Never>?

    init(center: ProactiveCenter, reminders: ReminderStore, isOn: @escaping @MainActor () -> Bool, openReminders: @escaping @MainActor () -> Void,
         now: @escaping @Sendable () -> Date = { Date() }, calendar: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent }) {
        self.center = center; self.reminders = reminders; self.isOn = isOn; self.openReminders = openReminders; self.now = now; self.calendar = calendar
    }

    // MARK: - Sources

    /// Listens to the digest: what it found in the last day, then everything it finds from now on.
    func start(items: AsyncStream<[DigestItem]>?, recent: @escaping @MainActor () async -> [DigestItem]) {
        guard digestTasks.isEmpty, let items else { return }
        digestTasks = [Task { [weak self] in for await batch in items { await self?.consider(batch) } }, Task { [weak self] in await self?.consider(await recent()) }]
    }

    /// Ends the subscription and takes back what it offered.
    func stop() {
        (digestTasks + [chatTask].compactMap { $0 }).forEach { $0.cancel() }
        (digestTasks, chatTask) = ([], nil)
        for id in ids { center.withdraw(id: id) }
        (offered, ids) = ([], [])
    }

    func consider(_ items: [DigestItem]) async {
        let (now, calendar) = (now(), calendar())
        await offer(items.compactMap { Self.candidate(from: $0, now: now, calendar: calendar) })
    }

    /// After a chat turn: the person's own words, read by Apple's model on this Mac, or by patterns when it cannot answer.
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
        let live = (try? await reminders.live(limit: 500)) ?? []
        guard !Task.isCancelled else { return }
        for item in fresh where !live.contains(where: { Promises.same($0.title, due: $0.dueAt, item.what, due: item.due, calendar: calendar) }) {
            let suggestion = Self.suggestion(for: item, now: now, calendar: calendar)
            ids.append(suggestion.id)
            if ids.count > Self.offeredLimit { ids.removeFirst() }
            center.submit(suggestion) { [weak self] action in await self?.accept(item, thenOpen: action == Self.changeAction) }
        }
    }

    /// Yes: the reminder goes into Rick's list with the quote as its reason and the places it came from. There is no editor for a reminder, so Change time makes it and opens the list,
    /// where it can be snoozed to another time.
    func accept(_ item: PromiseCandidate, thenOpen: Bool) async {
        do {
            _ = try await reminders.add(ReminderDraft(title: Self.line(item.what, limit: ReminderStore.maxTitle), dueAt: item.due, why: item.quote, frameID: item.frameID, chatID: item.chatID, meetingID: item.meetingID), now: now())
            if thenOpen { openReminders() }
        } catch { RickLog.error("A reminder for a promise could not be saved: \(error.localizedDescription)") }
    }

    // MARK: - Mapping

    /// A promise or deadline the model is sure of, with a time: the item's due day, or a time its words name, read from when it was on screen. O(length).
    static func candidate(from item: DigestItem, now: Date, calendar: Calendar) -> PromiseCandidate? {
        guard item.kind == .promise || item.kind == .deadline, item.confidence >= Promises.minConfidence else { return nil }
        guard let due = item.due.flatMap({ PromiseTime.moment(on: $0, now: now, calendar: calendar) }) ?? PromiseTime.when(in: item.quote + " " + item.text, now: item.time, calendar: calendar) else { return nil }
        return PromiseCandidate(what: item.text, quote: item.quote, due: due, source: .screen, confidence: item.confidence, origin: item.appName, frameID: item.frameID)
    }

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
        case .screen: item.origin.isEmpty ? String(localized: "Seen on your screen: “\(quote)”") : String(localized: "Seen in \(item.origin): “\(quote)”")
        case .chat: String(localized: "You said: “\(quote)”")
        case .meeting: String(localized: "From the meeting “\(item.origin)”: “\(quote)”")
        }
        return Suggestion(id: Promises.id(item, calendar: calendar), kind: .promise, urgency: Promises.urgency(due: item.due, now: now), confidence: item.confidence,
                          title: String(localized: "Remind you \(when): \(what)?"), detail: detail,
                          links: .init(frameId: item.frameID.map(String.init), chatId: item.chatID, meetingId: item.meetingID), expires: Promises.expiry(due: item.due, now: now),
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
