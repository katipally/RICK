@preconcurrency import Contacts
import EventKit
import Foundation
import RChat
import RHome
import SQLite3

private func accessError(_ what: String, pane: String) -> ChatError {
    .unavailable("\(what) access is off for Rick. Enable it in System Settings > Privacy & Security > \(pane), then ask again.")
}

public actor LiveEventStore: EventStoring {
    /// One store for the app, so a tool set built for each turn does not register another with the account daemons.
    public static let shared = LiveEventStore()
    /// Created on first use: a store registers with the account daemons, which a Mac that never touches Calendar or Reminders should not pay for.
    private lazy var store = EKEventStore()
    private var calendar: Calendar { .current }

    public init() {}

    private func authorize(_ type: EKEntityType) async throws {
        let (name, pane) = type == .event ? ("Calendar", "Calendars") : ("Reminders", "Reminders")
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return
        case .notDetermined:
            let granted = try await (type == .event ? store.requestFullAccessToEvents() : store.requestFullAccessToReminders())
            guard granted else { throw accessError(name, pane: pane) }
        default: throw accessError(name, pane: pane)
        }
    }

    // MARK: Events

    /// A range of years of busy calendars can hold tens of thousands of occurrences; the model reads a page of them.
    static let eventCap = 500

    public func events(from: Date, to: Date) async throws -> [EventItem] { try await eventPage(from: from, to: to).items }

    /// EventKit hands over every occurrence at once, so only the conversion to `EventItem` is bounded. O(n log n) for the sort.
    public func eventPage(from: Date, to: Date) async throws -> EventPage {
        try await authorize(.event)
        let all = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil)).sorted { $0.startDate < $1.startDate }
        return EventPage(items: all.prefix(Self.eventCap).map(item), more: max(all.count - Self.eventCap, 0))
    }

    public func event(id: String) async throws -> EventItem { item(try await find(id)) }

    public func addEvent(_ change: EventChange) async throws -> EventItem {
        try await authorize(.event)
        let event = EKEvent(eventStore: store)
        event.calendar = try calendar(named: change.calendar, type: .event)
        try apply(change, to: event)
        try store.save(event, span: .thisEvent)
        return item(event)
    }

    public func editEvent(id: String, _ change: EventChange) async throws -> EventItem {
        let event = try await find(id)
        if let name = change.calendar { event.calendar = try calendar(named: name, type: .event) }
        try apply(change, to: event)
        try store.save(event, span: .thisEvent)
        return item(event)
    }

    public func removeEvent(id: String) async throws {
        try store.remove(try await find(id), span: .thisEvent)
    }

    private func apply(_ change: EventChange, to event: EKEvent) throws {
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

    private func item(_ e: EKEvent) -> EventItem {
        let id = e.eventIdentifier ?? ""
        return EventItem(id: e.hasRecurrenceRules ? "\(id)@\(Int(e.startDate.timeIntervalSince1970))" : id, title: e.title ?? "", start: e.startDate, end: e.endDate,
                         allDay: e.isAllDay, location: e.location ?? "", notes: e.notes ?? "", calendar: e.calendar?.title ?? "", attendees: (e.attendees ?? []).filter { !$0.isCurrentUser }.compactMap { $0.name ?? ($0.url.scheme == "mailto" ? String($0.url.absoluteString.dropFirst("mailto:".count)) : nil) },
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
        let predicate = store.predicateForReminders(in: nil)
        let calendar = calendar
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
        try apply(change, to: reminder)
        try store.save(reminder, commit: true)
        return Self.item(reminder, calendar)
    }

    public func editReminder(id: String, _ change: ReminderChange) async throws -> ReminderItem {
        let reminder = try await findReminder(id)
        if let list = change.list { reminder.calendar = try calendar(named: list, type: .reminder) }
        try apply(change, to: reminder)
        try store.save(reminder, commit: true)
        return Self.item(reminder, calendar)
    }

    public func removeReminder(id: String) async throws {
        try store.remove(try await findReminder(id), commit: true)
    }

    private func apply(_ change: ReminderChange, to reminder: EKReminder) throws {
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

public actor LiveContacts: ContactSearching {
    /// One store for the app, so each caller does not register its own with the account daemons.
    public static let shared = LiveContacts()
    /// Created on first use: a store registers with the account daemons, which a Mac that never touches Contacts should not pay for.
    private lazy var store = CNContactStore()
    public init() {}

    public func requestAccess() async { _ = try? await store.requestAccess(for: .contacts) }

    private var card: (item: ContactItem?, read: Bool) = (nil, false)

    private static var keys: [CNKeyDescriptor] { [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey].map { $0 as CNKeyDescriptor } }

    /// The person's own card, read once and kept. Not kept when Contacts is not allowed, so allowing it later takes effect.
    private func ownCard() async -> ContactItem? {
        if card.read { return card.item }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return nil }
        nonisolated(unsafe) let store = store
        let item: ContactItem? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: (try? store.unifiedMeContactWithKeys(toFetch: Self.keys)).map(Self.item))
            }
        }
        card = (item, true)
        return item
    }

    /// The emails and phone numbers on the person's own card, then the emails of their system accounts. Empty when none can be read, with no prompt.
    public func myHandles() async -> [String] {
        let card = await ownCard().map { $0.emails + $0.phones } ?? []
        return card + (await accountAddresses()).map(\.address)
    }

    private static let accountTypes: [String: String] = ["com.apple.account.AppleAccount": "Apple ID", "com.apple.account.Google": "mail account", "com.apple.account.IMAP": "mail account",
                                                         "com.apple.account.Exchange": "mail account", "com.apple.account.Yahoo": "mail account", "com.apple.account.AOL": "mail account"]

    /// The Apple ID from the legacy iCloud preferences, then the active accounts the Accounts database lists. The Accounts database is protected, so a signed app without Full Disk Access cannot open it and logs that; an unreadable source adds nothing. O(accounts).
    public func accountAddresses() async -> [OwnAddress] {
        await Task.detached(priority: .utility) { Self.readAccountAddresses() }.value
    }

    private static func readAccountAddresses() -> [OwnAddress] {
        let legacy = (CFPreferencesCopyValue("Accounts" as CFString, "MobileMeAccounts" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [[String: Any]] ?? [])
            .compactMap { $0["AccountID"] as? String }.map { OwnAddress($0, source: "Apple ID") }
        var found = legacy, db: OpaquePointer?, rows: OpaquePointer?
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Accounts/Accounts4.sqlite").path
        let opened = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        if opened != SQLITE_OK {
            RickLog.error("Accounts4.sqlite could not be opened (code \(opened)): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "no handle"). Full Disk Access may be off.")
        } else {
            sqlite3_busy_timeout(db, 500)
            let sql = "SELECT t.ZIDENTIFIER, a.ZUSERNAME FROM ZACCOUNT a JOIN ZACCOUNTTYPE t ON a.ZACCOUNTTYPE = t.Z_PK WHERE a.ZACTIVE = 1 AND a.ZUSERNAME LIKE '%@%' ORDER BY a.Z_PK"
            let prepared = sqlite3_prepare_v2(db, sql, -1, &rows, nil)
            if prepared != SQLITE_OK {
                RickLog.error("Accounts4.sqlite could not be read (code \(prepared)): \(String(cString: sqlite3_errmsg(db))). Full Disk Access may be off.")
            } else {
                while sqlite3_step(rows) == SQLITE_ROW {
                    guard let type = sqlite3_column_text(rows, 0).map({ String(cString: $0) }), let source = accountTypes[type], let name = sqlite3_column_text(rows, 1).map({ String(cString: $0) }) else { continue }
                    found.append(OwnAddress(name, source: source))
                }
            }
            sqlite3_finalize(rows)
        }
        sqlite3_close(db)
        var seen = Set<String>()
        return found.filter { $0.address.contains("@") && seen.insert($0.address.lowercased()).inserted }
    }

    public func me() async throws -> ContactItem? {
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { _ = try await store.requestAccess(for: .contacts) }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { throw accessError("Contacts", pane: "Contacts") }
        return await ownCard()
    }

    private static func item(_ contact: CNContact) -> ContactItem {
        let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return ContactItem(name: name.isEmpty ? (contact.nickname.isEmpty ? contact.organizationName : contact.nickname) : name,
                           organization: name.isEmpty ? "" : contact.organizationName,
                           phones: contact.phoneNumbers.map(\.value.stringValue), emails: contact.emailAddresses.map { $0.value as String })
    }

    public func search(_ query: String, limit: Int) async throws -> [ContactItem] {
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined { _ = try await store.requestAccess(for: .contacts) }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { throw accessError("Contacts", pane: "Contacts") }
        nonisolated(unsafe) let predicate: NSPredicate
        if query.contains("@") { predicate = CNContact.predicateForContacts(matchingEmailAddress: query) }
        else if query.filter(\.isNumber).count >= 5, query.allSatisfy({ $0.isNumber || " +-().".contains($0) }) { predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: query)) }
        else { predicate = CNContact.predicateForContacts(matchingName: query) }
        // The fetch blocks on the contacts daemon, so it runs on a dispatch thread; CNContactStore is documented thread-safe for fetches.
        nonisolated(unsafe) let store = store
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try store.unifiedContacts(matching: predicate, keysToFetch: Self.keys).prefix(limit).map(Self.item) })
            }
        }
    }
}
