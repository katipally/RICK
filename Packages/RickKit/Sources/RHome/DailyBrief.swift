import Foundation

public enum BriefKind: String, Codable, Sendable, CaseIterable { case morning, evening }

/// What a brief row's button does. The id travels through `Suggestion.Action.id`, so the app maps it back with `init(id:)`.
public enum BriefAction: Equatable, Sendable {
    case openReminders, openMemory, openTimeTravel, remindTomorrow
    case openChat(String), openFrame(Int64), openTask(String), done(reminder: String)

    public var id: String {
        switch self {
        case .openReminders: "reminders"
        case .openMemory: "memory"
        case .openTimeTravel: "time-travel"
        case .remindTomorrow: "tomorrow"
        case .openChat(let id): "chat:\(id)"
        case .openFrame(let id): "frame:\(id)"
        case .openTask(let id): "task:\(id)"
        case .done(let id): "done:\(id)"
        }
    }

    public init?(id: String) {
        let cut = id.firstIndex(of: ":")
        let (head, rest) = (String(id[..<(cut ?? id.endIndex)]), cut.map { String(id[id.index(after: $0)...]) } ?? "")
        switch head {
        case "reminders" where rest.isEmpty: self = .openReminders
        case "memory" where rest.isEmpty: self = .openMemory
        case "time-travel" where rest.isEmpty: self = .openTimeTravel
        case "tomorrow" where rest.isEmpty: self = .remindTomorrow
        case "chat" where !rest.isEmpty: self = .openChat(rest)
        case "frame": guard let frame = Int64(rest) else { return nil }; self = .openFrame(frame)
        case "task" where !rest.isEmpty: self = .openTask(rest)
        case "done" where !rest.isEmpty: self = .done(reminder: rest)
        default: return nil
        }
    }
}

public struct BriefEvent: Sendable, Equatable {
    public var id: String
    public var title: String
    public var start: Date
    public var allDay: Bool
    /// What the last related meeting left behind, such as its summary, shown under the event.
    public var prep: String?
    public init(id: String, title: String, start: Date, allDay: Bool = false, prep: String? = nil) {
        self.id = id; self.title = title; self.start = start; self.allDay = allDay; self.prep = prep
    }
}

public struct BriefReminder: Sendable, Equatable {
    public var id: String
    public var title: String
    public var due: Date
    public init(id: String, title: String, due: Date) { self.id = id; self.title = title; self.due = due }
}

/// Something still open that is not a reminder: a promise or loose end Rick saw on screen, a task that needs the person, a meeting's action item or a follow-up.
public struct BriefItem: Sendable, Equatable, Identifiable {
    public enum Source: String, Sendable { case promise, openLoop, task, meeting, followUp }
    public var id: String
    public var source: Source
    public var text: String
    public var due: Date?
    public var frameID: Int64?
    public var chatID: String?
    public var taskID: String?
    public var meetingID: String?
    public init(id: String, source: Source, text: String, due: Date? = nil, frameID: Int64? = nil, chatID: String? = nil, taskID: String? = nil, meetingID: String? = nil) {
        self.id = id; self.source = source; self.text = text; self.due = due; self.frameID = frameID; self.chatID = chatID; self.taskID = taskID; self.meetingID = meetingID
    }
}

public struct BriefActivity: Sendable, Equatable {
    public struct App: Sendable, Equatable {
        public var name: String
        public var seconds: Int
        public init(name: String, seconds: Int) { self.name = name; self.seconds = seconds }
    }
    /// Longest first.
    public var apps: [App]
    public var meetings: Int
    public var topics: [String]
    public init(apps: [App] = [], meetings: Int = 0, topics: [String] = []) { self.apps = apps; self.meetings = meetings; self.topics = topics }
}

/// Everything a brief reads, as plain values. Each closure answers with nothing when its source is off or fails, so one missing source never blocks the others.
public struct BriefSources: Sendable {
    public var events: @Sendable (DateInterval) async -> [BriefEvent]
    /// Reminders still to do whose time falls in the interval. A start of `.distantPast` takes in everything overdue.
    public var reminders: @Sendable (DateInterval) async -> [BriefReminder]
    /// Promises and open loops the screen digest found since the date.
    public var screenItems: @Sendable (Date) async -> [BriefItem]
    /// Action items from meetings that started since the date and were neither turned into reminders nor dismissed.
    public var meetingItems: @Sendable (Date) async -> [BriefItem]
    /// Tasks waiting on the person.
    public var tasks: @Sendable () async -> [BriefItem]
    /// Follow-ups that come due in the interval.
    public var followUps: @Sendable (DateInterval) async -> [BriefItem]
    public var activity: @Sendable (DateInterval) async -> BriefActivity

    public init(events: @escaping @Sendable (DateInterval) async -> [BriefEvent] = { _ in [] },
                reminders: @escaping @Sendable (DateInterval) async -> [BriefReminder] = { _ in [] },
                screenItems: @escaping @Sendable (Date) async -> [BriefItem] = { _ in [] },
                meetingItems: @escaping @Sendable (Date) async -> [BriefItem] = { _ in [] },
                tasks: @escaping @Sendable () async -> [BriefItem] = { [] },
                followUps: @escaping @Sendable (DateInterval) async -> [BriefItem] = { _ in [] },
                activity: @escaping @Sendable (DateInterval) async -> BriefActivity = { _ in BriefActivity() }) {
        self.events = events; self.reminders = reminders; self.screenItems = screenItems; self.meetingItems = meetingItems
        self.tasks = tasks; self.followUps = followUps; self.activity = activity
    }
}

/// What `BriefBuilder.gather` read, before the held queue is added.
public struct BriefGathered: Sendable, Equatable {
    public var kind: BriefKind
    public var now: Date
    var events: [BriefEvent] = []
    var reminders: [BriefReminder] = []
    var items: [BriefItem] = []
    var followUps: [BriefItem] = []
    var activity = BriefActivity()
}

public struct Brief: Sendable, Equatable {
    public var kind: BriefKind
    public var title: String
    public var card: SuggestionCard
    /// Things the card lists, hidden "+N more" ones included. A summary line of the day counts only in the evening.
    public var count: Int
    /// Items the person may want a reminder for tomorrow.
    public var leftovers: [BriefItem]
    /// A brief says nothing when this is false.
    public var hasContent: Bool { count > 0 }
}

/// Builds the morning and the end-of-day brief in code, with no model. Reading is `gather` (the only async part); `build` is pure, so the same input gives the same card.
public struct BriefBuilder: Sendable {
    public static let rowCap = 5
    public static let textLimit = 140
    /// Under this a day's screen time is not worth a line.
    static let minSummary = 900
    static let minApp = 300

    let sources: BriefSources
    let calendar: Calendar
    let locale: Locale

    public init(sources: BriefSources, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) {
        self.sources = sources; self.calendar = calendar; self.locale = locale
    }

    /// The same builder minus what came from screen history and meeting transcripts, for a reader that is not on this Mac.
    public func withoutScreenAndMeetings() -> BriefBuilder {
        var quiet = sources
        let events = sources.events
        quiet.events = { await events($0).map { var event = $0; event.prep = nil; return event } }
        quiet.screenItems = { _ in [] }
        quiet.meetingItems = { _ in [] }
        quiet.activity = { _ in BriefActivity() }
        return BriefBuilder(sources: quiet, calendar: calendar, locale: locale)
    }

    // MARK: - Reading

    public func gather(_ kind: BriefKind, now: Date) async -> BriefGathered {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86_400)
        var g = BriefGathered(kind: kind, now: now)
        switch kind {
        case .morning:
            g.events = await sources.events(DateInterval(start: today, end: tomorrow))
            g.reminders = await sources.reminders(DateInterval(start: .distantPast, end: tomorrow))
            g.items = await sources.screenItems(yesterday) + sources.meetingItems(yesterday) + sources.tasks()
            g.followUps = await sources.followUps(DateInterval(start: today, end: tomorrow))
            g.activity = await sources.activity(DateInterval(start: yesterday, end: today))
        case .evening:
            let dayAfter = calendar.date(byAdding: .day, value: 1, to: tomorrow) ?? tomorrow.addingTimeInterval(86_400)
            g.events = await sources.events(DateInterval(start: tomorrow, end: dayAfter))
            g.reminders = await sources.reminders(DateInterval(start: tomorrow, end: dayAfter))
            g.items = await sources.screenItems(today) + sources.meetingItems(today) + sources.tasks()
            g.activity = await sources.activity(DateInterval(start: today, end: max(now, today)))
        }
        return g
    }

    // MARK: - Layout

    /// Turns what was read and what the engine held for the brief into a card. O(n) in the items, which the row cap then bounds.
    public func build(_ g: BriefGathered, queued: [Suggestion]) -> Brief {
        var sections: [SuggestionCard.Section] = []
        var count = 0
        var leftovers: [BriefItem] = []

        func add(_ id: String, _ title: String, _ rows: [SuggestionCard.Row], more: BriefAction? = nil) {
            guard !rows.isEmpty else { return }
            count += rows.count
            var shown = Array(rows.prefix(Self.rowCap))
            if rows.count > Self.rowCap {
                shown.append(.init(id: "\(id).more", title: String(localized: "+\(rows.count - Self.rowCap) more"), symbol: "ellipsis",
                                   actions: more.map { [.init(id: $0.id, label: String(localized: "Open"))] } ?? []))
            }
            sections.append(.init(id: id, title: title, rows: shown))
        }

        let items = Self.unique(g.items)
        let itemRows = items.map(row)
        let reminderRows = g.reminders.sorted { ($0.due, $0.id) < ($1.due, $1.id) }.map { row($0, overdueBefore: calendar.startOfDay(for: g.now)) }
        let summary = summaryRow(g.activity, id: g.kind == .morning ? "yesterday.summary" : "today.summary")
        let queueRows = queued.filter { $0.kind != .brief }.map(row)
        let eventRows = g.events.sorted { ($0.allDay ? 0 : 1, $0.start, $0.id) < ($1.allDay ? 0 : 1, $1.start, $1.id) }.map(row)

        switch g.kind {
        case .morning:
            add("today", String(localized: "Today"), eventRows)
            add("due", String(localized: "Due today"), reminderRows, more: .openReminders)
            add("loose", String(localized: "Loose ends from yesterday"), itemRows, more: .openTimeTravel)
            add("followups", String(localized: "Follow-ups today"), g.followUps.map(row))
            add("noticed", String(localized: "Rick noticed"), queueRows)
            leftovers = items
            if count > 0, let summary { sections.append(.init(id: "yesterday", title: String(localized: "Yesterday"), rows: [summary])) }
        case .evening:
            if let summary { sections.append(.init(id: "today", title: String(localized: "Today"), rows: [summary])); count += 1 }
            add("left", String(localized: "Left"), itemRows + reminderRows, more: .openReminders)
            add("tomorrow", String(localized: "Tomorrow"), eventRows)
            add("noticed", String(localized: "Rick noticed"), queueRows)
            leftovers = items
        }

        let card = SuggestionCard(sections: sections)
        return Brief(kind: g.kind, title: title(g.kind, count: count, now: g.now), card: card, count: count, leftovers: leftovers)
    }

    func title(_ kind: BriefKind, count: Int, now: Date) -> String {
        switch kind {
        case .morning:
            let afternoon = calendar.component(.hour, from: now) >= 12
            return switch (afternoon, count) {
            case (false, 1): String(localized: "Good morning: 1 thing")
            case (false, _): String(localized: "Good morning: \(count) things")
            case (true, 1): String(localized: "Good afternoon: 1 thing")
            case (true, _): String(localized: "Good afternoon: \(count) things")
            }
        case .evening:
            return count == 1 ? String(localized: "Your day: 1 thing") : String(localized: "Your day: \(count) things")
        }
    }

    // MARK: - Rows

    private func row(_ event: BriefEvent) -> SuggestionCard.Row {
        let time = event.allDay ? String(localized: "All day") : event.start.formatted(timeStyle)
        return .init(id: "event.\(event.id)", title: Self.clip(event.title), detail: [time, event.prep.map(Self.clip)].compactMap { $0 }.joined(separator: " · "), symbol: "calendar")
    }

    private func row(_ reminder: BriefReminder, overdueBefore start: Date) -> SuggestionCard.Row {
        let detail = reminder.due < start ? String(localized: "Overdue") : reminder.due.formatted(timeStyle)
        return .init(id: "reminder.\(reminder.id)", title: Self.clip(reminder.title), detail: detail, symbol: "bell",
                     actions: [.init(id: BriefAction.done(reminder: reminder.id).id, label: String(localized: "Done"), keepsOpen: true), .init(id: BriefAction.openReminders.id, label: String(localized: "Open"))])
    }

    private func row(_ item: BriefItem) -> SuggestionCard.Row {
        let target: BriefAction? = item.frameID.map(BriefAction.openFrame) ?? item.taskID.map(BriefAction.openTask) ?? item.chatID.map(BriefAction.openChat)
        let symbol = switch item.source { case .promise: "checkmark.circle"; case .openLoop: "arrow.uturn.backward.circle"; case .task: "tray.full"; case .meeting: "person.2"; case .followUp: "clock.arrow.circlepath" }
        return .init(id: "item.\(item.id)", title: Self.clip(item.text), detail: item.due.map { $0.formatted(timeStyle) }, symbol: symbol,
                     actions: target.map { [.init(id: $0.id, label: String(localized: "Open"))] } ?? [])
    }

    /// A held suggestion keeps its own wording. Its buttons are lost with the handler `takeBriefQueue` drops, so the row opens where its links lead.
    private func row(_ held: Suggestion) -> SuggestionCard.Row {
        let target: (BriefAction, String)? = if held.kind == .memory { (.openMemory, String(localized: "Review")) }
        else if held.links.reminderId != nil { (.openReminders, String(localized: "Open")) }
        else if let id = held.links.frameId.flatMap({ Int64($0) }) { (.openFrame(id), String(localized: "Open")) }
        else if let id = held.links.taskId { (.openTask(id), String(localized: "Open")) }
        else if let id = held.links.chatId { (.openChat(id), String(localized: "Open")) }
        else { nil }
        return .init(id: "held.\(held.id)", title: Self.clip(held.title), detail: held.detail.map(Self.clip), symbol: "sparkles",
                     actions: target.map { [.init(id: $0.0.id, label: $0.1)] } ?? [])
    }

    private func summaryRow(_ activity: BriefActivity, id: String) -> SuggestionCard.Row? {
        var parts = activity.apps.filter { $0.seconds >= Self.minApp }.prefix(3).map { "\(duration($0.seconds)) \($0.name)" }
        if activity.meetings > 0 { parts.append(activity.meetings == 1 ? String(localized: "1 meeting") : String(localized: "\(activity.meetings) meetings")) }
        let tracked = activity.apps.reduce(0) { $0 + $1.seconds }
        guard !parts.isEmpty, tracked >= Self.minSummary || activity.meetings > 0 else { return nil }
        let topics = activity.topics.prefix(3).joined(separator: ", ")
        return .init(id: id, title: Self.clip(parts.joined(separator: ", ")), detail: topics.isEmpty ? nil : Self.clip(topics), symbol: "chart.bar")
    }

    // MARK: - Helpers

    private var timeStyle: Date.FormatStyle { Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone) }

    private func duration(_ seconds: Int) -> String {
        let minutes = (seconds + 30) / 60
        let (h, m) = (minutes / 60, minutes % 60)
        return h > 0 && m > 0 ? String(localized: "\(h)h \(m)m") : h > 0 ? String(localized: "\(h)h") : String(localized: "\(m)m")
    }

    /// First of each wording, ignoring case and spacing. O(n).
    static func unique(_ items: [BriefItem]) -> [BriefItem] {
        var seen = Set<String>()
        return items.filter { item in
            let key = item.text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    static func clip(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > textLimit ? String(flat.prefix(textLimit - 1)) + "…" : flat
    }

    /// 9:00 on the day after `date`, in the calendar's zone, for "Remind me tomorrow".
    public static func tomorrowMorning(after date: Date, calendar: Calendar) -> Date {
        let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) ?? date.addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: next) ?? next.addingTimeInterval(9 * 3_600)
    }
}
