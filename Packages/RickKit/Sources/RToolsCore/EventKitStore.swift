import EventKit
import Foundation
import RChat

/// Calendar and Reminders through EventKit. Access is requested on first use, so a person who never asks for either is never prompted.
public actor EventKitStore: EventStoring {
    /// One store for the app, so a tool set built for each turn does not register another with the account daemons.
    public static let shared = EventKitStore()
    /// Created on first use: a store registers with the account daemons, which a person who never touches Calendar or Reminders should not pay for.
    private lazy var store = EKEventStore()
    private var calendar: Calendar { .current }
    /// A range of years of busy calendars can hold tens of thousands of occurrences; the model reads a page of them.
    static let eventCap = 500

    public init() {}

    private func authorize(_ type: EKEntityType) async throws {
        let (name, pane) = type == .event ? ("Calendar", "Calendars") : ("Reminders", "Reminders")
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return
        case .notDetermined:
            let granted = try await (type == .event ? store.requestFullAccessToEvents() : store.requestFullAccessToReminders())
            guard granted else { throw Self.accessError(name, pane: pane) }
        default: throw Self.accessError(name, pane: pane)
        }
    }

    private static func accessError(_ what: String, pane: String) -> ChatError {
        #if os(macOS)
        let settings = "System Settings"
        #else
        let settings = "Settings"
        #endif
        return .unavailable("\(what) access is off for Rick. Enable it in \(settings) > Privacy & Security > \(pane), then ask again.")
    }

    // MARK: Events

    public func events(from: Date, to: Date) async throws -> [EventItem] { try await eventPage(from: from, to: to).items }

    /// EventKit hands over every occurrence at once, so only the conversion to `EventItem` is bounded. O(n log n) for the sort.
    public func eventPage(from: Date, to: Date) async throws -> RToolsCore.EventPage {
        try await authorize(.event)
        let all = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil)).sorted { $0.startDate < $1.startDate }
        return RToolsCore.EventPage(items: all.prefix(Self.eventCap).map(Self.item), more: max(all.count - Self.eventCap, 0))
    }

    public func event(id: String) async throws -> EventItem { Self.item(try await find(id)) }

    public func addEvent(_ change: EventChange) async throws -> EventItem {
        try await authorize(.event)
        let event = EKEvent(eventStore: store)
        event.calendar = try calendar(named: change.calendar, type: .event)
        apply(change, to: event)
        try store.save(event, span: .thisEvent)
        return Self.item(event)
    }

    public func editEvent(id: String, _ change: EventChange) async throws -> EventItem {
        let event = try await find(id)
        if let name = change.calendar { event.calendar = try calendar(named: name, type: .event) }
        apply(change, to: event)
        try store.save(event, span: .thisEvent)
        return Self.item(event)
    }

    public func removeEvent(id: String) async throws { try store.remove(try await find(id), span: .thisEvent) }

    private func apply(_ change: EventChange, to event: EKEvent) {
        if let title = change.title { event.title = title }
        if let allDay = change.allDay { event.isAllDay = allDay }
        if let start = change.start { event.startDate = start }
        if let end = change.end { event.endDate = end }
        if let location = change.location { event.location = location }
        if let notes = change.notes { event.notes = notes }
    }

    /// A recurring event's id carries the start of the occurrence: `identifier@seconds`.
    private func find(_ id: String) async throws -> EKEvent {
        try await authorize(.event)
        let found: EKEvent?
        if let at = id.lastIndex(of: "@"), let seconds = TimeInterval(id[id.index(after: at)...]), seconds.isFinite {
            let base = String(id[..<at]), start = Date(timeIntervalSince1970: seconds)
            found = store.events(matching: store.predicateForEvents(withStart: start.addingTimeInterval(-1), end: start.addingTimeInterval(1), calendars: nil))
                .first { $0.eventIdentifier == base && abs($0.startDate.timeIntervalSince(start)) < 1 }
        } else { found = store.event(withIdentifier: id) }
        guard let found else { throw ChatError.invalidRequest("No event with that id. List events again.") }
        return found
    }

    private static func item(_ e: EKEvent) -> EventItem {
        let id = e.eventIdentifier ?? ""
        return EventItem(id: e.hasRecurrenceRules ? "\(id)@\(Int(e.startDate.timeIntervalSince1970))" : id, title: e.title ?? "", start: e.startDate, end: e.endDate,
                         allDay: e.isAllDay, location: e.location ?? "", notes: e.notes ?? "", calendar: e.calendar?.title ?? "",
                         attendees: (e.attendees ?? []).filter { !$0.isCurrentUser }.compactMap { $0.name ?? ($0.url.scheme == "mailto" ? String($0.url.absoluteString.dropFirst("mailto:".count)) : nil) },
                         busy: e.availability != .free && e.status != .canceled && (e.attendees?.first(where: \.isCurrentUser)?.participantStatus ?? .accepted) != .declined)
    }

    /// With `creating`, a reminders list that does not exist yet is made, in the account that holds the default list.
    private func calendar(named name: String?, type: EKEntityType, creating: Bool = false) throws -> EKCalendar {
        let all = store.calendars(for: type)
        if let name {
            if let match = all.first(where: { $0.allowsContentModifications && $0.title.caseInsensitiveCompare(name) == .orderedSame }) { return match }
            if creating, type == .reminder, !all.contains(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }), let source = store.defaultCalendarForNewReminders()?.source {
                let list = EKCalendar(for: .reminder, eventStore: store)
                list.title = name; list.source = source
                try store.saveCalendar(list, commit: true)
                return list
            }
            throw ChatError.invalidRequest("No editable \(type == .event ? "calendar" : "list") named “\(name)”. Available: " + all.filter(\.allowsContentModifications).map(\.title).joined(separator: ", "))
        }
        guard let fallback = type == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders() else {
            throw ChatError.unavailable("No default \(type == .event ? "calendar" : "reminders list") is set up. Create one in the Calendar or Reminders app.")
        }
        return fallback
    }

    // MARK: Reminders

    public func reminders(includeDone: Bool) async throws -> [ReminderItem] {
        try await authorize(.reminder)
        let predicate = store.predicateForReminders(in: nil), calendar = calendar
        return await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { @Sendable found in
                continuation.resume(returning: (found ?? []).filter { includeDone || !$0.isCompleted }.map { Self.item($0, calendar) })
            }
        }
    }

    public func reminder(id: String) async throws -> ReminderItem { Self.item(try await findReminder(id), calendar) }

    public func addReminder(_ change: ReminderChange) async throws -> ReminderItem {
        try await authorize(.reminder)
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = try calendar(named: change.list, type: .reminder, creating: true)
        apply(change, to: reminder)
        try store.save(reminder, commit: true)
        return Self.item(reminder, calendar)
    }

    public func editReminder(id: String, _ change: ReminderChange) async throws -> ReminderItem {
        let reminder = try await findReminder(id)
        if let list = change.list { reminder.calendar = try calendar(named: list, type: .reminder) }
        apply(change, to: reminder)
        try store.save(reminder, commit: true)
        return Self.item(reminder, calendar)
    }

    public func removeReminder(id: String) async throws { try store.remove(try await findReminder(id), commit: true) }

    private func apply(_ change: ReminderChange, to reminder: EKReminder) {
        if let title = change.title { reminder.title = title }
        if let notes = change.notes { reminder.notes = notes }
        if let done = change.done { reminder.isCompleted = done }
        if let due = change.due {
            let hasTime = change.dueHasTime ?? true
            reminder.dueDateComponents = calendar.dateComponents(hasTime ? [.calendar, .timeZone, .year, .month, .day, .hour, .minute] : [.calendar, .year, .month, .day], from: due)
            reminder.alarms?.forEach(reminder.removeAlarm)
            if hasTime { reminder.addAlarm(EKAlarm(absoluteDate: due)) }
        }
        if let repeats = change.repeats {
            reminder.recurrenceRules?.forEach(reminder.removeRecurrenceRule)
            reminder.addRecurrenceRule(EKRecurrenceRule(recurrenceWith: Self.frequency(repeats), interval: 1, end: nil))
        }
    }

    private static func frequency(_ repeats: ReminderRepeat) -> EKRecurrenceFrequency {
        switch repeats { case .daily: .daily; case .weekly: .weekly; case .monthly: .monthly }
    }

    private func findReminder(_ id: String) async throws -> EKReminder {
        try await authorize(.reminder)
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw ChatError.invalidRequest("No reminder with that id. List reminders again.") }
        return reminder
    }

    private static func item(_ r: EKReminder, _ calendar: Calendar) -> ReminderItem {
        let components = r.dueDateComponents
        return ReminderItem(id: r.calendarItemIdentifier, title: r.title ?? "", due: components.flatMap { calendar.date(from: $0) },
                            dueHasTime: components?.hour != nil, done: r.isCompleted, notes: r.notes ?? "", list: r.calendar?.title ?? "",
                            repeats: r.recurrenceRules?.first.flatMap { rule in rule.interval == 1 ? ReminderRepeat.allCases.first { Self.frequency($0) == rule.frequency } : nil })
    }
}
