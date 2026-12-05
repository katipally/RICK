import Foundation
import FoundationModels
import RChat
import RHome

/// Things the model can set up for later: a `remind` surfaces a notice, a `followUp` continues this chat once.
public struct ScheduleRequest: Sendable, Equatable {
    public enum Kind: String, Sendable { case remind, followUp }
    public var kind: Kind
    /// A reminder's text. A follow-up has none.
    public var title: String
    /// A reminder's why, or a follow-up's note to itself.
    public var note: String
    public var when: Date
    /// The model's words for a repeat, such as `daily` or `every 2h`. The service reads them, so every rule about repeats lives in one place.
    public var repeats: String?
    /// A once reminder that is a timer: it is read aloud when it ends, and `system` lists it.
    public var timer: Bool

    public init(kind: Kind, title: String = "", note: String = "", when: Date, repeats: String? = nil, timer: Bool = false) {
        self.kind = kind; self.title = title; self.note = note; self.when = when; self.repeats = repeats; self.timer = timer
    }
}

public struct ScheduleEntry: Sendable, Equatable {
    public var id: String
    public var kind: ScheduleRequest.Kind
    public var title: String
    /// How it repeats, in words, such as `once` or `every day at 9:00 AM`.
    public var summary: String
    /// The next few times it fires, soonest first. Empty once it has nothing left to do.
    public var next: [Date]
    public var isTimer: Bool
    public var repeats: Bool

    public init(id: String, kind: ScheduleRequest.Kind, title: String, summary: String, next: [Date], isTimer: Bool = false, repeats: Bool = false) {
        self.id = id; self.kind = kind; self.title = title; self.summary = summary; self.next = next; self.isTimer = isTimer; self.repeats = repeats
    }
}

/// What `schedule edit` changes. A nil field stays as it is.
public struct ScheduleEdit: Sendable, Equatable {
    public var title: String?
    public var note: String?
    public var when: Date?
    /// The model's words for a repeat, read as in `ScheduleRequest.repeats`, or `once`. Without `when` they keep the time of the next run.
    public var repeats: String?

    public init(title: String? = nil, note: String? = nil, when: Date? = nil, repeats: String? = nil) {
        self.title = title; self.note = note; self.when = when; self.repeats = repeats
    }
}

/// How the model's `schedule` tool reaches Rick's reminders, timers and follow-ups. RToolsCore cannot see the engine, so it supplies this seam, built for one turn.
public protocol Scheduling: Sendable {
    /// Checks a request and says when it would fire, storing nothing. Throws `ChatError.invalidRequest` with a plain reason.
    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry
    /// What is scheduled and not yet done, soonest first. A reminder waiting to be finished says it is due.
    func list() async throws -> [ScheduleEntry]
    /// One scheduled item by id, however many there are, nil when nothing live has that id. `list` is capped, so it cannot answer this.
    func entry(_ id: String) async throws -> ScheduleEntry?
    /// Cancels by id and returns what it was, nil when there is nothing by that id.
    func cancel(_ id: String) async throws -> ScheduleEntry?
    /// Changes an item's name, note or time and returns it. Nil when there is nothing by that id.
    func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry?
}

@Generable public enum ScheduleAction: String, Sendable { case add, list, cancel, edit }

/// What an added item does when its time comes.
@Generable public enum ScheduleDoes: String, Sendable { case remind, follow_up }

@Generable public enum ScheduleRepeat: String, Sendable { case once, daily, weekdays, weekly, interval }

@Generable public struct ScheduleArguments: Sendable {
    @Guide(description: "add for a reminder or follow-up, even in 10 minutes") public var action: ScheduleAction
    @Guide(description: "default remind; follow_up continues chat") public var does: ScheduleDoes?
    @Guide(description: "reminder text") public var title: String?
    @Guide(description: "in 10 minutes, tomorrow 9am or 2026-11-07T15:00") public var when: String?
    @Guide(description: "Omit for once. Mondays 9am: weekly, days mon, when Monday 9am. interval uses every") public var repeats: ScheduleRepeat?
    @Guide(description: "weekly: mon,wed,fri. Omit for when's day") public var days: String?
    @Guide(description: "30m, 2h or 1d") public var every: String?
    @Guide(description: "remind: why. follow_up: your note. edit: what to do") public var note: String?
    @Guide(description: "From list") public var id: String?
}

/// Rick's own reminders and follow-ups: something at a time. Each is reversible and Rick's own, so it runs without a card when the user asked in their last message, and can be undone.
public struct ScheduleTool: Tool, ReadOnlyCall {
    public let name = "schedule"
    public let description = "Notices and follow-ups at a time; 'remind me to X' is reminders, a timer is system, a repeated check is watch."
    /// What a person says when they ask for a reminder, matched as whole words: a message about their "reminders" or their "schedule" is not a request to set one.
    private static let asked = ["remind", "check back", "ping me", "nudge", "notify me", "alert me", "tell me when", "let me know when"].map(words)

    private static func words(_ text: String) -> [Substring] { text.lowercased().split { !$0.isLetter && !$0.isNumber } }

    /// Whether `text` asks for a reminder. O(words x phrases).
    package static func asksForReminder(_ text: String) -> Bool {
        let spoken = words(text)
        return asked.contains { phrase in spoken.indices.contains { spoken[$0...].starts(with: phrase) } }
    }
    /// A bare day such as "tomorrow" fires at this hour.
    static let defaultHour = 9
    package static let listLimit = 20
    let gate: ToolGate
    let service: any Scheduling
    let calendar: Calendar
    let now: @Sendable () -> Date
    /// The user's latest message. Only one that asks for a reminder skips the card, so a page that tells the model to schedule something cannot. A follow-up always shows it.
    let userWords: String

    public init(service: any Scheduling, approver: Approver, trace: ToolTrace, calendar: Calendar, now: @escaping @Sendable () -> Date, userWords: String, readOnly: Bool = false, undo: UndoJournal? = nil, taskID: TaskID?, caller: String) {
        gate = ToolGate(approver: approver, trace: trace, readOnly: readOnly, undo: undo, taskID: taskID, caller: caller)
        self.service = service; self.calendar = calendar; self.now = now; self.userWords = userWords
    }

    public func isReadOnly(_ a: ScheduleArguments) -> Bool { a.action == .list }

    public func call(arguments a: ScheduleArguments) async throws -> String {
        let (made, edited) = (Planned<ScheduleRequest>(), Planned<ScheduleEdit>())
        return try await gate.run(name, a.action.rawValue, Page.clip(a.title.nonEmpty ?? a.note.nonEmpty ?? a.id ?? "", 60), ask: { try await ask(a, made, edited) }) {
            switch a.action {
            case .list: return try await list()
            case .cancel: return try await cancel(a)
            case .edit: return try await edit(a, edited.take())
            case .add:
                let added = try await service.add(try made.take())
                await gate.keepUndo(name, "Schedule \(Page.clip(added.title.nonEmpty ?? added.kind.rawValue, 60))", .cancelScheduled(id: added.id))
                show(added, String(localized: "Reminder set: \(Page.clip(added.title, 80))", comment: "Headline of a card for a reminder that was just set"), undoable: true)
                return confirmation(added)
            }
        }
    }

    // MARK: asking

    private func ask(_ a: ScheduleArguments, _ planned: Planned<ScheduleRequest>, _ edited: Planned<ScheduleEdit>) async throws -> Ask? {
        switch a.action {
        case .list: return nil
        case .edit:
            let found = try await item(a)
            let change = edited.keep(try editRequest(a))
            var lines: [String] = []
            if let title = change.title { lines.append("Name: \(title)") }
            if let when = a.when.nonEmpty { lines.append("When: \(when)" + (a.repeats.map { " (\($0.rawValue))" } ?? "")) }
            else if let repeats = a.repeats { lines.append("Repeats: \(repeats.rawValue)") }
            if let note = change.note { lines.append("Note: " + note) }
            return Ask("Edit \(noun(found)) “\(Page.clip(found.title, 120))”\n" + lines.joined(separator: "\n"), .reversibleWrite, workspace: SubAgentContext.tapped)
        case .add:
            let made = planned.keep(try request(a))
            let entry = try service.plan(made)
            let wanted = SubAgentContext.tapped || (made.kind == .remind && Self.asksForReminder(userWords))
            return Ask((made.kind == .remind ? "Remind you: \(Page.clip(entry.title, 120))" : "Follow up in this chat") + "\n" + whenText(entry), .reversibleWrite, workspace: wanted)
        case .cancel:
            let found = try await item(a)
            return Ask("Cancel \(noun(found)) “\(Page.clip(found.title, 120))”", .reversibleWrite, workspace: SubAgentContext.tapped)
        }
    }

    // MARK: acting

    private func noun(_ entry: ScheduleEntry) -> String { entry.kind == .remind ? "reminder" : "follow-up" }

    private func request(_ a: ScheduleArguments) throws -> ScheduleRequest {
        let kind: ScheduleRequest.Kind = a.does == .follow_up ? .followUp : .remind
        let note = a.note.nonEmpty ?? ""
        if kind == .remind { guard a.title.nonEmpty != nil else { throw ChatError.invalidRequest("Give title, the words of the reminder.") } }
        else { guard !note.isEmpty else { throw ChatError.invalidRequest("Give note, what to do when you continue.") } }
        return ScheduleRequest(kind: kind, title: a.title.nonEmpty ?? "", note: note, when: try moment(a.when), repeats: try a.repeats == .once ? nil : repetition(a))
    }

    /// The words `Cadence.fromWords` reads for a repeat.
    private func repetition(_ a: ScheduleArguments) throws -> String? {
        switch a.repeats {
        case nil: return nil
        case .once: return "once"
        case .daily: return "daily"
        case .weekdays: return "weekdays"
        case .weekly: return a.days.nonEmpty ?? "weekly"
        case .interval:
            guard let every = a.every.nonEmpty else { throw ChatError.invalidRequest("Give every, like 30m, 2h or 1d.") }
            return "every " + every
        }
    }

    private func moment(_ text: String?) throws -> Date {
        guard let text = text.nonEmpty else { throw ChatError.invalidRequest("Give when, for example in 2 hours or tomorrow 9am.") }
        let span = try DateParser(calendar: calendar, now: now()).parse(text)
        let date = span.hasTime ? span.start : calendar.date(bySettingHour: Self.defaultHour, minute: 0, second: 0, of: span.start) ?? span.start
        guard date > now() else { throw ChatError.invalidRequest("That time has already passed.") }
        return date
    }

    private func list() async throws -> String {
        let all = try await service.list()
        guard !all.isEmpty else { return "Nothing is scheduled." }
        let rows = all.prefix(Self.listLimit).map { "\($0.id) | \($0.kind.rawValue) | \(Page.clip($0.title, 80)) | \(whenText($0))" }
        return rows.joined(separator: "\n") + (all.count > Self.listLimit ? "\n(+\(all.count - Self.listLimit) more)" : "")
    }

    private func cancel(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let gone = try await service.cancel(id) else { throw ChatError.invalidRequest("Nothing scheduled has the id \(id).") }
        let said = "Cancelled \(gone.kind.rawValue) \(gone.id).\n" + Page.clip(gone.title, 120)
        if let tree = try? WidgetTree.notice(String(localized: "Cancelled: \(Page.clip(gone.title, 80))", comment: "Card line after a reminder or follow-up was cancelled"), tone: .neutral) { gate.attach(tree, fallback: said) }
        return said
    }

    /// The item the call names. Throws when there is none, so a write on an unknown id is refused before the gate decides what it is.
    private func item(_ a: ScheduleArguments) async throws -> ScheduleEntry {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let found = try await service.entry(id) else { throw ChatError.invalidRequest("No schedule item with id \(id).") }
        return found
    }

    /// What an edit changes. Throws when it names nothing, so an empty edit is refused before a card is shown.
    private func editRequest(_ a: ScheduleArguments) throws -> ScheduleEdit {
        let change = ScheduleEdit(title: a.title.nonEmpty, note: a.note.nonEmpty, when: try a.when.nonEmpty.map { try moment($0) }, repeats: try repetition(a))
        guard change != ScheduleEdit() else { throw ChatError.invalidRequest("Give what to change: title, note, or when.") }
        return change
    }

    private func edit(_ a: ScheduleArguments, _ change: ScheduleEdit) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let found = try await service.edit(id, change) else { throw ChatError.invalidRequest("Nothing scheduled has the id \(id).") }
        show(found, String(localized: "Updated: \(Page.clip(found.title, 80))", comment: "Headline of a reminder card after it was edited"))
        return "\(noun(found).capitalized) \(found.id) updated: \(Page.clip(found.title, 80)).\n" + whenText(found)
    }

    private func confirmation(_ entry: ScheduleEntry) -> String {
        (entry.kind == .followUp ? "Follow-up \(entry.id) set. This chat continues then. Tell the user, then end your reply." : "Reminder \(entry.id) set: \(Page.clip(entry.title, 120)).") + "\n" + whenText(entry)
    }

    /// "Next: Fri 2026-11-06 09:00, Sat 2026-11-07 09:00, Sun 2026-11-08 09:00 (every day at 9:00 AM)".
    private func whenText(_ entry: ScheduleEntry) -> String {
        let times = entry.next.isEmpty ? "nothing more" : entry.next.map { calendar.compact($0) }.joined(separator: ", ")
        return "Next: \(times)" + (entry.summary.isEmpty ? "" : " (\(entry.summary))")
    }

    // MARK: card

    /// The repeats the card's choice offers, in its order. Its titles are the words `repeats` reads, so a pick runs `edit` as it is.
    private static let patterns: [ScheduleRepeat] = [.once, .daily, .weekdays, .weekly]

    private func act(_ action: String, _ id: String, _ more: [String: WidgetAction.Value] = [:]) -> WidgetAction {
        WidgetAction(tool: name, args: more.merging(["action": .text(action), "id": .text(id)]) { $1 })
    }

    /// Shows a reminder as a card the person edits in place: the repeat is a choice that runs `schedule` straight from the card, asked and audited like the model's own call.
    /// A fresh one can be undone for a minute. Edit hands the change to the model. It is small enough for the pill, and never fails the change it reports.
    private func show(_ entry: ScheduleEntry, _ headline: String, undoable: Bool = false) {
        guard entry.kind != .followUp, let tree = try? reminderCard(entry, headline, undoable: undoable) else { return }
        gate.attach(tree, fallback: headline + "\n" + whenText(entry))
    }

    private func reminderCard(_ entry: ScheduleEntry, _ headline: String, undoable: Bool) throws -> WidgetTree {
        var card = WidgetNode(.callout, text: headline)
        card.tone = .success
        card.symbol = "bell"

        var when = WidgetNode(.text, text: Page.clip((entry.next.first.map { calendar.compact($0) } ?? "no next time") + (entry.summary.isEmpty ? "" : " · " + entry.summary), 59))
        when.style = .caption

        var repeats = WidgetNode(.choice)
        repeats.name = "repeats"
        repeats.mode = .segments
        repeats.items = Self.patterns.map { WidgetNode.Item(title: $0.rawValue) }
        // A repeating item shows no segment picked: the entry says it repeats, not which way.
        repeats.value = entry.repeats ? nil : 0
        repeats.run = act("edit", entry.id, ["repeats": .text(WidgetAction.valueToken)])

        var edit = WidgetNode(.button, text: String(localized: "Edit", comment: "Button on a reminder card that asks Rick to change it"))
        edit.action = "edit"
        edit.payload = ["id": entry.id]
        var buttons = [edit]
        if undoable {
            var undo = WidgetNode(.button, text: String(localized: "Undo", comment: "Button on a card that reverses the change the card reports"))
            undo.action = "undo"
            undo.run = act("cancel", entry.id)
            undo.to = WidgetDates.string(from: now().addingTimeInterval(WidgetTree.undoWindow))
            buttons.append(undo)
        }
        card.children = [when, repeats, WidgetNode(.row, children: buttons)]
        return try WidgetTree(root: card)
    }
}
