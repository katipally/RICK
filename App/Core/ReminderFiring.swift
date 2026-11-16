import Foundation
import RHome
import RStore

/// What happens when reminders come due: each becomes an urgent suggestion for the nudge engine, which decides when and how it shows.
/// A reminder is something the person asked for, so the nudge switches never silence it: with them off it goes out as a notification instead of a pill,
/// and one that expires unseen is notified as well. It stays listed as due in Routines until it is done.
@MainActor
enum ReminderFiring {
    static let doneAction = "done", snoozeAction = "snooze", openAction = "open"
    /// Starts the suggestion id of a timer, which is how the app knows to read it aloud.
    static let timerIDPrefix = "timer."
    /// Starts the suggestion id of a reminder or timer that came up late, which the app shows but never reads aloud.
    static let lateIDPrefix = "late."
    /// A pill nobody answered for this long is dropped; the reminder stays due in Routines.
    static let lifetime: TimeInterval = 6 * 3_600
    static let snooze: TimeInterval = 3_600

    /// Hands the reminders to the engine. The id carries the due time, so a repeating reminder or a snoozed one is a new suggestion each time and is never taken for a duplicate. O(due).
    static func fire(_ due: [Routine], at now: Date, center: ProactiveCenter, store: RoutineStore, pills: ReminderPills? = nil, notify: (@MainActor ([Routine], Date) -> Void)? = nil, openList: @escaping @MainActor () -> Void) {
        var unshown = false
        for reminder in due { RickLog.info("Reminder fired: \(reminder.id) \(reminder.name.prefix(60)), due \((reminder.nextAt ?? now).formatted(.iso8601))") }
        let byID = Dictionary(due.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for notice in ReminderNotices.make(due, at: now) {
            let expires = now.addingTimeInterval(lifetime)
            guard let reminder = notice.reminderID.flatMap({ byID[$0] }) else {
                unshown = Self.mute(center.submit(Suggestion(id: "reminder.many.\(Int(now.timeIntervalSince1970))", kind: .reminder, urgency: .urgent, title: notice.title, detail: notice.body, expires: expires,
                                                                     actions: [.init(id: openAction, label: String(localized: "Open Routines"), role: .primary)])) { _ in openList() }) || unshown
                continue
            }
            let shown = suggestion(for: reminder, notice: notice, expires: expires)
            pills?.track(shown.id, of: reminder, firedAt: now)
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

    static func suggestion(for reminder: Routine, notice: ReminderNotice, expires: Date) -> Suggestion {
        Suggestion(id: "\(notice.late ? lateIDPrefix : reminder.timer ? timerIDPrefix : "reminder.")\(reminder.id).\(Int((reminder.nextAt ?? expires).timeIntervalSince1970))", kind: .reminder, urgency: .urgent, confidence: 1, title: notice.title, detail: notice.body,
                   links: .init(chatId: reminder.chatID, meetingId: reminder.meetingID, taskId: reminder.taskID, reminderId: reminder.id),
                   expires: expires, actions: [.init(id: doneAction, label: String(localized: "Done"), role: .primary), .init(id: snoozeAction, label: String(localized: "Snooze 1 hour"))])
    }
}

/// Takes a reminder's pill back when the reminder changes under it: finished, dismissed, deleted or snoozed from the Routines tab while the pill is still up or waiting for a calm moment.
@MainActor
final class ReminderPills {
    private static let limit = 50
    private let center: ProactiveCenter
    private let store: RoutineStore
    /// Suggestion id to the reminder it shows and the time it was surfaced, oldest first.
    private var shown: [(id: String, reminderID: String, firedAt: Date)] = []
    private var watcher: Task<Void, Never>?

    init(center: ProactiveCenter, store: RoutineStore) { self.center = center; self.store = store }

    func track(_ id: String, of reminder: Routine, firedAt: Date) {
        shown.append((id, reminder.id, firedAt))
        if shown.count > Self.limit { shown.removeFirst() }
    }

    func start() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .rickRoutinesChanged) { await self?.sweep() }
        }
    }

    func stop() { watcher?.cancel(); watcher = nil }

    /// Withdraws the pill of every tracked reminder that is no longer waiting on the person for the time it was shown for. O(tracked) reads.
    func sweep() async {
        var stale: Set<String> = []
        for entry in shown {
            do {
                let current = try await store.routine(entry.reminderID)
                // The database keeps milliseconds, so the same instant reads back a hair off.
                if let current, current.isLive, let seen = current.notifiedAt, abs(seen.timeIntervalSince(entry.firedAt)) < 1 { continue }
                stale.insert(entry.id)
            } catch { continue }
        }
        for id in stale { center.withdraw(id: id) }
        shown.removeAll { stale.contains($0.id) }
    }
}
