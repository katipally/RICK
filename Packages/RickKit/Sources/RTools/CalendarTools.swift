import Foundation
import FoundationModels
import RChat

@Generable public enum RecordAction: String, Sendable { case list, search, create, update, delete }

@Generable public struct CalendarArguments: Sendable {
    public var action: RecordAction
    @Guide(description: "ISO 8601 or today, tomorrow, this week, fri 3pm. list/search: range start") public var start: String?
    @Guide(description: "End time or range end") public var end: String?
    @Guide(description: "Search text") public var query: String?
    @Guide(description: "Event id from list") public var id: String?
    public var title: String?
    public var location: String?
    public var notes: String?
    @Guide(description: "Calendar name") public var calendar: String?
    public var allDay: Bool?
    public var offset: Int?
}

public struct CalendarTool: Tool, ConcurrentRead, ReadOnlyCall {
    public let name = "calendar"
    public let description = "Read and edit Calendar events. Create, update and delete run without a card."
    let gate: ToolGate
    let store: any EventStoring
    let calendar: Calendar
    let now: @Sendable () -> Date

    static func moreNote(_ more: Int) -> String { more > 0 ? "\n(\(more) more, narrow the range)" : "" }

    public func isReadOnly(_ a: CalendarArguments) -> Bool { a.action == .list || a.action == .search }

    public func call(arguments a: CalendarArguments) async throws -> String {
        let action = a.action.rawValue
        return try await gate.run(name, action, a.query ?? a.title ?? a.start ?? "", ask: { try await approval(a) }) {
            let dates = DateParser(calendar: calendar, now: now())
            switch a.action {
            case .list:
                let range = try dates.window(start: a.start, end: a.end)
                let page = try await store.eventPage(from: range.from, to: range.to)
                return Page.lines(page.items.map(line), offset: a.offset, empty: "No events in that range.", limit: gate.window) + Self.moreNote(page.more)
            case .search:
                guard let query = a.query.nonEmpty else { throw ChatError.invalidRequest("Provide query.") }
                let range = a.start.nonEmpty == nil ? (from: now().addingTimeInterval(-30 * 86_400), to: now().addingTimeInterval(365 * 86_400)) : try dates.window(start: a.start, end: a.end)
                let page = try await store.eventPage(from: range.from, to: range.to)
                let found = page.items.filter {
                    [$0.title, $0.location, $0.notes].contains { $0.localizedCaseInsensitiveContains(query) }
                }
                return Page.lines(found.map(line), offset: a.offset, empty: "No matching events.", limit: gate.window) + Self.moreNote(page.more)
            case .create:
                let added = try await store.addEvent(try createChange(a, dates))
                try? await gate.journal(name, "Create event “\(added.title)”", .removeEvent(id: added.id))
                return "Created: " + line(added)
            case .update:
                let current = try await store.event(id: try id(a))
                try await gate.journal(name, "Change event “\(current.title)”", .revertEvent(current))
                return "Updated: " + line(try await store.editEvent(id: current.id, try updateChange(a, current, dates)))
            case .delete:
                let current = try await store.event(id: try id(a))
                try await gate.journal(name, "Delete event “\(current.title)”", .recreateEvent(current))
                try await store.removeEvent(id: current.id)
                return "Deleted: " + line(current)
            }
        }
    }

    public func runsUnasked(_ a: CalendarArguments) async -> Bool {
        guard [.list, .search].contains(a.action) else { return false }
        return await gate.runsUnasked(name, a.action.rawValue, ask: { try await approval(a) })
    }

    /// Validates first, so a bad call fails before the user is asked.
    private func approval(_ a: CalendarArguments) async throws -> ToolGate.Ask? {
        let dates = DateParser(calendar: calendar, now: now())
        switch a.action {
        case .list, .search: return nil
        case .create:
            let change = try createChange(a, dates)
            return Ask("Create event “\(change.title!)” on \(calendar.compact(change.start!, time: change.allDay != true))" + (a.location.nonEmpty.map { " at \($0)" } ?? ""), .reversibleWrite)
        case .update:
            let current = try await store.event(id: try id(a))
            _ = try updateChange(a, current, dates)
            return Ask("Change event “\(current.title)” on \(calendar.compact(current.start)): " + changes(a), .reversibleWrite)
        case .delete:
            let current = try await store.event(id: try id(a))
            return Ask("Delete event “\(current.title)” on \(calendar.compact(current.start))", .destructive)
        }
    }

    private func changes(_ a: CalendarArguments) -> String {
        [a.title.map { "title “\($0)”" }, a.start.nonEmpty.map { "start \($0)" }, a.end.nonEmpty.map { "end \($0)" },
         a.location.map { "location “\($0)”" }, a.notes.map { _ in "notes" }, a.calendar.map { "calendar \($0)" }].compactMap { $0 }.joined(separator: ", ")
    }

    private func id(_ a: CalendarArguments) throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Provide id from calendar list.") }
        return id
    }

    private func createChange(_ a: CalendarArguments, _ dates: DateParser) throws -> EventChange {
        guard let title = a.title.nonEmpty else { throw ChatError.invalidRequest("Provide title.") }
        guard let startText = a.start.nonEmpty else { throw ChatError.invalidRequest("Provide start.") }
        let start = try dates.parse(startText)
        let allDay = a.allDay ?? !start.hasTime
        let end = try a.end.nonEmpty.map(dates.parse)
        var finish = allDay ? (end?.end ?? start.end).addingTimeInterval(-1) : (end.map { $0.hasTime ? $0.start : $0.end } ?? start.start.addingTimeInterval(3600))
        if allDay && finish < start.start { finish = start.start }
        guard allDay || finish > start.start else { throw ChatError.invalidRequest("The end is before the start.") }
        return EventChange(title: title, start: start.start, end: finish, allDay: allDay, location: a.location, notes: a.notes, calendar: a.calendar.nonEmpty)
    }

    private func updateChange(_ a: CalendarArguments, _ current: EventItem, _ dates: DateParser) throws -> EventChange {
        var change = EventChange(title: a.title.nonEmpty, allDay: a.allDay, location: a.location, notes: a.notes, calendar: a.calendar.nonEmpty)
        let start = try a.start.nonEmpty.map(dates.parse)
        let end = try a.end.nonEmpty.map(dates.parse)
        if let start {
            change.start = start.start
            change.end = end.map { $0.hasTime ? $0.start : $0.end } ?? start.start.addingTimeInterval(current.end.timeIntervalSince(current.start))
        } else if let end { change.end = end.hasTime ? end.start : end.end }
        guard change != EventChange() else { throw ChatError.invalidRequest("Nothing to change. Provide title, start, end, location, notes or calendar.") }
        guard (change.end ?? current.end) >= (change.start ?? current.start) else { throw ChatError.invalidRequest("The end is before the start.") }
        return change
    }

    private func line(_ e: EventItem) -> String {
        var when = e.allDay ? calendar.compact(e.start, time: false) + " all-day" : calendar.compact(e.start)
        if !e.allDay { when += calendar.isDate(e.start, inSameDayAs: e.end) ? "-" + calendar.compact(e.end).suffix(5) : " → " + calendar.compact(e.end) }
        return [e.id, when, e.title, e.location.nonEmpty.map { "@" + $0 }, e.calendar.nonEmpty.map { "[\($0)]" }].compactMap { $0 }.joined(separator: " | ")
    }
}

@Generable public struct RemindersArguments: Sendable {
    public var action: RecordAction
    @Guide(description: "ISO 8601 or today, tomorrow, 6pm, fri 9am. create/update: due. list: range start; omit for all open") public var due: String?
    @Guide(description: "list: range end") public var end: String?
    @Guide(description: "Search text") public var query: String?
    @Guide(description: "Reminder id from list") public var id: String?
    public var title: String?
    public var notes: String?
    @Guide(description: "Reminders list name") public var list: String?
    @Guide(description: "update: mark completed. list: include completed") public var done: Bool?
    public var offset: Int?
}

public struct RemindersTool: Tool, ConcurrentRead, ReadOnlyCall {
    public let name = "reminders"
    public let description = "Apple Reminders lists, not 'remind me'. Create, update and delete run without a card."
    let gate: ToolGate
    let store: any EventStoring
    let calendar: Calendar
    let now: @Sendable () -> Date

    public func isReadOnly(_ a: RemindersArguments) -> Bool { a.action == .list || a.action == .search }

    public func call(arguments a: RemindersArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, a.query ?? a.title ?? a.due ?? "", ask: { try await approval(a) }) {
            let dates = DateParser(calendar: calendar, now: now())
            switch a.action {
            case .list, .search:
                let query = a.query.nonEmpty
                if a.action == .search, query == nil { throw ChatError.invalidRequest("Provide query.") }
                let window = a.due.nonEmpty == nil ? nil : try dates.window(start: a.due, end: a.end)
                let found = try await store.reminders(includeDone: a.done == true).filter { item in
                    if let query, ![item.title, item.notes].contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return false }
                    if let window { return item.due.map { $0 >= window.from && $0 < window.to } ?? false }
                    return true
                }
                // Dated first, soonest first; undated last. O(n log n).
                let sorted = found.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
                return Page.lines(sorted.map(line), offset: a.offset, empty: "No reminders.", limit: gate.window)
            case .create:
                let added = try await store.addReminder(try create(a, dates))
                try? await gate.journal(name, "Add reminder “\(added.title)”", .removeReminder(id: added.id))
                return "Created: " + line(added)
            case .update:
                let current = try await store.reminder(id: try id(a))
                try await gate.journal(name, "Change reminder “\(current.title)”", .revertReminder(current))
                return "Updated: " + line(try await store.editReminder(id: current.id, try update(a, dates)))
            case .delete:
                let current = try await store.reminder(id: try id(a))
                try await gate.journal(name, "Delete reminder “\(current.title)”", .recreateReminder(current))
                try await store.removeReminder(id: current.id)
                return "Deleted: " + line(current)
            }
        }
    }

    public func runsUnasked(_ a: RemindersArguments) async -> Bool {
        guard [.list, .search].contains(a.action) else { return false }
        return await gate.runsUnasked(name, a.action.rawValue, ask: { try await approval(a) })
    }

    private func approval(_ a: RemindersArguments) async throws -> ToolGate.Ask? {
        let dates = DateParser(calendar: calendar, now: now())
        switch a.action {
        case .list, .search: return nil
        case .create:
            let new = try create(a, dates)
            return Ask("Add reminder “\(new.title!)”" + (new.due.map { " due \(calendar.compact($0, time: new.dueHasTime == true))" } ?? ""), .reversibleWrite)
        case .update:
            let current = try await store.reminder(id: try id(a))
            _ = try update(a, dates)
            let edits = [a.title.nonEmpty.map { "title “\($0)”" }, a.due.nonEmpty.map { "due \($0)" }, a.notes.map { _ in "notes" }, a.list.nonEmpty.map { "list \($0)" }, a.done.map { $0 ? "mark done" : "mark not done" }]
            return Ask("Change reminder “\(current.title)”: " + edits.compactMap { $0 }.joined(separator: ", "), .reversibleWrite)
        case .delete:
            return Ask("Delete reminder “\(try await store.reminder(id: try id(a)).title)”", .destructive)
        }
    }

    private func id(_ a: RemindersArguments) throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Provide id from reminders list.") }
        return id
    }

    private func create(_ a: RemindersArguments, _ dates: DateParser) throws -> ReminderChange {
        guard let title = a.title.nonEmpty else { throw ChatError.invalidRequest("Provide title.") }
        return try change(a, title: title, dates)
    }

    private func update(_ a: RemindersArguments, _ dates: DateParser) throws -> ReminderChange {
        let change = try change(a, title: a.title.nonEmpty, dates, done: a.done)
        guard change != ReminderChange() else { throw ChatError.invalidRequest("Nothing to change. Provide title, due, notes, list or done.") }
        return change
    }

    private func change(_ a: RemindersArguments, title: String?, _ dates: DateParser, done: Bool? = nil) throws -> ReminderChange {
        let due = try a.due.nonEmpty.map(dates.parse)
        return ReminderChange(title: title, due: due?.start, dueHasTime: due?.hasTime, done: done, notes: a.notes, list: a.list.nonEmpty)
    }

    private func line(_ r: ReminderItem) -> String {
        [r.id, r.done ? "[x]" : "[ ]", r.title, r.due.map { "due " + calendar.compact($0, time: r.dueHasTime) }, r.list.nonEmpty.map { "[\($0)]" }]
            .compactMap { $0 }.joined(separator: " | ")
    }
}
