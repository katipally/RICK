import Foundation
import RHome
import RPhone
import RStore
import UserNotifications

/// Hands the soonest live reminders and timers to iOS as local notifications, so they go off on this iPhone even when the Mac is off.
/// Quiet hours move an alert to the end of the window it would fall in; the item keeps its own time in the agenda.
/// Each request's identifier is the agenda item's id. A repeating item has only its next time scheduled; the pass after it fires or is marked done moves it on, and an item done or snoozed on another device arrives by sync and is rescheduled or removed.
@MainActor
final class ReminderAlerts {
    /// iOS keeps at most 64 pending requests per app; the rest are left free.
    static let limit = 60
    private static let coalesce = Duration.milliseconds(500)

    private let agenda: AgendaStore
    private let settings: ConfigFile<RickSettings>
    private var pass: Task<Void, Never>?

    init(agenda: AgendaStore, settings: ConfigFile<RickSettings>) { self.agenda = agenda; self.settings = settings }

    /// Brings the pending requests in step with the agenda. A burst of calls makes one pass, and a pass never overlaps the one before it.
    func refresh() {
        let previous = pass
        previous?.cancel()
        pass = Task { [agenda, settings] in
            await previous?.value
            guard (try? await Task.sleep(for: Self.coalesce)) != nil else { return }
            await Self.apply(agenda, settings)
        }
    }

    /// O(n log n) for the n items held, plus one request per item that changed. Zero live reminders removes every request this class made.
    private static func apply(_ agenda: AgendaStore, _ settings: ConfigFile<RickSettings>) async {
        let items: [AgendaItem]
        do { items = try await agenda.list([.reminder, .timer]) } catch {
            RickLog.error("Reminder alerts could not read the agenda: \(error.localizedDescription)")
            return
        }
        let now = Date.now
        let center = UNUserNotificationCenter.current()
        // Only reminders use calendar triggers on this phone, so those are the requests this class owns.
        let ours = await center.pendingNotificationRequests().filter { $0.trigger is UNCalendarNotificationTrigger }
        let scheduled = Dictionary(ours.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        let quiet = settings.value.proactive
        // A time already past with its request still pending is a held alert that has not gone off, so it stays and goes soon if the hours no longer hold it. One with no request went off already.
        let soonest = items.compactMap { item -> (item: AgendaItem, fire: Date)? in
            guard item.isLive, let due = item.nextAt, due > now || scheduled[item.id] != nil else { return nil }
            return (item, max(QuietAlerts.releaseDate(raised: due, settings: quiet) ?? due, now.addingTimeInterval(1)))
        }
        .sorted { $0.fire < $1.fire }
        .prefix(limit)
        // Without a yes to notifications a reminder would never go off here, so the first one asks if setup did not.
        if !soonest.isEmpty, await center.notificationSettings().authorizationStatus == .notDetermined { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
        let wanted = Set(soonest.map(\.item.id))
        center.removePendingNotificationRequests(withIdentifiers: ours.map(\.identifier).filter { !wanted.contains($0) })
        for (item, date) in soonest {
            let zone = item.zone.flatMap(TimeZone.init(identifier:))
            var calendar = Calendar.current
            if let zone { calendar.timeZone = zone }
            var when = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            // Without a zone the item follows the device, so the wall-clock time floats with it.
            when.timeZone = zone
            if let existing = scheduled[item.id], (existing.trigger as? UNCalendarNotificationTrigger)?.dateComponents == when,
               existing.content.title == item.title, existing.content.body == item.note { continue }
            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.note
            content.sound = .default
            do { try await center.add(UNNotificationRequest(identifier: item.id, content: content, trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: false))) }
            catch { RickLog.error("Could not schedule a reminder alert: \(error.localizedDescription)") }
        }
    }
}
