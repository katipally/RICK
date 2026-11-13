import Foundation
import RHome
import RStore

/// What happens when reminders come due: each becomes an urgent suggestion for the nudge engine, which decides when and how it shows.
/// A reminder is something the person asked for, so the nudge switches never silence it: with them off it goes out as a notification instead of a pill,
/// and one that expires unseen is notified as well. It stays listed as due in Routines > One-time until it is done.
@MainActor
enum ReminderFiring {
    static let doneAction = "done", snoozeAction = "snooze", openAction = "open"
    /// A pill nobody answered for this long is dropped; the reminder stays due in Routines.
    static let lifetime: TimeInterval = 6 * 3_600
    static let snooze: TimeInterval = 3_600

    /// Hands the reminders to the engine. The id carries the due time, so a repeating reminder or a snoozed one is a new suggestion each time and is never taken for a duplicate. O(due).
    static func fire(_ due: [Reminder], at now: Date, center: ProactiveCenter, store: ReminderStore, pills: ReminderPills? = nil, notify: (@MainActor ([Reminder], Date) -> Void)? = nil, openList: @escaping @MainActor () -> Void) {
        var unshown = false
        for reminder in due { RickLog.info("Reminder fired: \(reminder.id) \(reminder.title.prefix(60)), due \(reminder.dueAt.formatted(.iso8601))") }
        let byID = Dictionary(due.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for notice in ReminderNotices.make(due, at: now) {
            let expires = now.addingTimeInterval(lifetime)
            guard let reminder = notice.reminderID.flatMap({ byID[$0] }) else {
                unshown = Self.mute(center.submit(Suggestion(id: "reminder.many.\(Int(now.timeIntervalSince1970))", kind: .reminder, urgency: .urgent, title: notice.title, detail: notice.body, expires: expires,
                                                                     actions: [.init(id: openAction, label: String(localized: "Open Reminders"), role: .primary)])) { _ in openList() }) || unshown
                continue
            }
            let shown = suggestion(for: reminder, notice: notice, expires: expires)
            pills?.track(shown.id, of: reminder)
            let decision = center.submit(shown) { action in
                do {
                    switch action {
                    case doneAction: try await store.complete(reminder.id, now: Date())
                    case snoozeAction: try await store.snooze(reminder.id, until: Date().addingTimeInterval(snooze))
                    default: break
                    }
                } catch { RickLog.error("Reminder \(reminder.id) could not be updated: \(error.localizedDescription)") }
            }
            unshown = Self.mute(decision) || unshown
        }
        if unshown { notify?(due, now) }
    }

    /// The nudge switches, not the reminder, decided to stay quiet.
    private static func mute(_ decision: ProactiveDecision) -> Bool { decision.outcome == .silent && (decision.reason == .off || decision.reason == .source) }

    static func suggestion(for reminder: Reminder, notice: ReminderNotice, expires: Date) -> Suggestion {
        Suggestion(id: "reminder.\(reminder.id).\(Int(reminder.dueAt.timeIntervalSince1970))", kind: .reminder, urgency: .urgent, confidence: 1, title: notice.title, detail: notice.body,
                   links: .init(chatId: reminder.chatID, meetingId: reminder.meetingID, taskId: reminder.taskID, reminderId: reminder.id),
                   expires: expires, actions: [.init(id: doneAction, label: String(localized: "Done"), role: .primary), .init(id: snoozeAction, label: String(localized: "Snooze 1 hour"))])
    }
}

/// Takes a reminder's pill back when the reminder changes under it: finished, dismissed, deleted or snoozed from History while the pill is still up or waiting for a calm moment.
@MainActor
final class ReminderPills {
    private static let limit = 50
    private let center: ProactiveCenter
    private let store: ReminderStore
    /// Suggestion id to the reminder it shows and the time that id was made for, oldest first.
    private var shown: [(id: String, reminderID: String, dueAt: Date)] = []
    private var watcher: Task<Void, Never>?

    init(center: ProactiveCenter, store: ReminderStore) { self.center = center; self.store = store }

    func track(_ id: String, of reminder: Reminder) {
        shown.append((id, reminder.id, reminder.dueAt))
        if shown.count > Self.limit { shown.removeFirst() }
    }

    func start() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .rickRemindersChanged) { await self?.sweep() }
        }
    }

    func stop() { watcher?.cancel(); watcher = nil }

    /// Withdraws the pill of every tracked reminder that is no longer live at the time it was shown for. O(tracked) reads.
    func sweep() async {
        var stale: Set<String> = []
        for entry in shown {
            do {
                let current = try await store.reminder(entry.reminderID)
                if let current, current.isLive, current.dueAt == entry.dueAt { continue }
                stale.insert(entry.id)
            } catch { continue }
        }
        for id in stale { center.withdraw(id: id) }
        shown.removeAll { stale.contains($0.id) }
    }
}
