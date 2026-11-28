import Foundation
import FoundationModels
import RChat
import RHome
import RStore

/// Things the model can set up for later. Every one is a routine with a schedule: a `remind` surfaces a notice, a `routine` runs its prompt as a task, a `followUp` continues this chat once.
public struct ScheduleRequest: Sendable, Equatable {
    public enum Kind: String, Sendable { case remind, followUp, routine }
    public var kind: Kind
    /// A reminder's text, or a routine's name. A follow-up has none.
    public var title: String
    /// A reminder's why, a follow-up's note to itself, or the prompt a routine runs each time.
    public var note: String
    public var when: Date
    /// The model's words for a repeat, such as `daily` or `every 2h`. The service reads them, so every rule about repeats lives in one place.
    public var repeats: String?
    /// A routine's proposed grants as `tool.action`, which the person approves with the routine. The service stores them on it.
    public var allow: [String]
    /// A once reminder that is a timer: it is read aloud when it ends, and `system` lists it.
    public var timer: Bool
    /// A routine's quiet check: each time it comes up the prompt runs only if this changed since the last time, at no model cost otherwise.
    public var check: ScheduleCheck?
    /// A routine's place, budget, notify and retry choices. Which model runs it is not here: that is the person's own choice, made in the app.
    public var options: RoutineOptions

    public init(kind: Kind, title: String = "", note: String = "", when: Date, repeats: String? = nil, allow: [String] = [], timer: Bool = false, check: ScheduleCheck? = nil, options: RoutineOptions = RoutineOptions()) {
        self.kind = kind; self.title = title; self.note = note; self.when = when; self.repeats = repeats; self.allow = allow; self.timer = timer; self.check = check; self.options = options
    }
}

/// What a routine watches, as the tool names it. `query` is a file's absolute path, or words to find in mail or messages, and is not used for the calendar.
public struct ScheduleCheck: Sendable, Equatable {
    public var watch: ScheduleWatch
    public var query: String?
    /// Calendar only: run this many minutes before an event with every word of `query` in its title or location, instead of when the calendar changes.
    public var lead: Int?
    public init(watch: ScheduleWatch, query: String? = nil, lead: Int? = nil) { self.watch = watch; self.query = query; self.lead = lead }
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
    /// The shape of its repeat, `once` or nil when it does not. Interval and custom day sets read as `interval` and `weekly`.
    public var repeats: ScheduleRepeat?
    public var enabled: Bool

    public init(id: String, kind: ScheduleRequest.Kind, title: String, summary: String, next: [Date], isTimer: Bool = false, repeats: ScheduleRepeat? = nil, enabled: Bool = true) {
        self.id = id; self.kind = kind; self.title = title; self.summary = summary; self.next = next; self.isTimer = isTimer; self.repeats = repeats; self.enabled = enabled
    }
}

/// One run of a routine: when it started and what came of it, in a few words.
public struct ScheduleRun: Sendable, Equatable {
    public var at: Date
    public var result: String
    public var taskID: TaskID?

    public init(at: Date, result: String, taskID: TaskID? = nil) { self.at = at; self.result = result; self.taskID = taskID }
}

/// What `schedule edit` changes on a routine. A nil field stays as it is.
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

/// How the model's `schedule` tool reaches Rick's routines, which hold its reminders, timers and follow-ups too. RTools cannot see the stores, so the engine supplies this seam, built for one turn.
public protocol Scheduling: Sendable {
    /// Checks a request and says when it would fire, storing nothing. Throws `ChatError.invalidRequest` with a plain reason.
    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry
    /// What is scheduled and not yet done, soonest first. One that is switched off says so in its summary, and a reminder waiting to be finished says it is due.
    func list() async throws -> [ScheduleEntry]
    /// One scheduled item by id, however many there are, nil when nothing live has that id. `list` is capped, so it cannot answer this.
    func entry(_ id: String) async throws -> ScheduleEntry?
    /// Cancels by id and returns what it was, nil when there is nothing by that id.
    func cancel(_ id: String) async throws -> ScheduleEntry?
    /// An item's recent runs, newest first. Nil when there is nothing by that id.
    func runs(of id: String) async throws -> [ScheduleRun]?
    /// Switches an item on or off and returns it. Nil when there is nothing by that id.
    func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry?
    /// Changes an item's name, note or schedule and returns it. Nil when there is nothing by that id.
    func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry?
    /// Starts a routine's prompt now as a background task the person is here for, so what needs an approval asks them. Nil when there is no routine by that id.
    func runNow(_ id: String) async throws -> BackgroundSummary?
}

extension Scheduling {
    public func runNow(_ id: String) async throws -> BackgroundSummary? { throw ChatError.invalidRequest("Run now is not available here.") }
    public func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? { throw ChatError.invalidRequest("Edit is not available here.") }
}

@Generable public enum ScheduleAction: String, Sendable { case add, list, cancel, runs, enable, disable, run_now, edit }

/// What an added item does when its time comes.
@Generable public enum ScheduleDoes: String, Sendable { case remind, run, follow_up }

@Generable public enum ScheduleWatch: String, Sendable { case mail, messages, calendar, file }

@Generable public enum ScheduleWhere: String, Sendable { case mac, anywhere }

@Generable public enum ScheduleNotify: String, Sendable { case always, worth_it, silent }

@Generable public enum ScheduleRepeat: String, Sendable { case once, daily, weekdays, weekly, interval }

@Generable public struct ScheduleArguments: Sendable {
    @Guide(description: "add for any new notice, follow-up or routine, even in 10 minutes. The others need an id from list") public var action: ScheduleAction
    @Guide(description: "add: remind is the default; run does the note as a task each time; follow_up continues this chat once") public var does: ScheduleDoes?
    @Guide(description: "add: a reminder's text, or a run's name. edit: the new name") public var title: String?
    @Guide(description: "add: in 10 minutes, tomorrow 9am or 2026-11-07T15:00. edit: the new first time") public var when: String?
    @Guide(description: "Omit for once. Every Monday at 9: weekly, days mon, when Monday 9am. interval uses every. edit: once or a repeat, at when or the same time") public var repeats: ScheduleRepeat?
    @Guide(description: "weekly: day names like mon,wed,fri; sat,sun for weekends. Omit for the day of when") public var days: String?
    @Guide(description: "interval: 30m, 2h or 1d") public var every: String?
    @Guide(description: "remind: why. follow_up: your note. run and edit: what to do") public var note: String?
    @Guide(description: "From list. edit: the item, with only what changes") public var id: String?
    @Guide(description: "run: tool.action names it may do while the user is away, comma separated, such as files.write. Only what it needs.") public var allow: String?
    @Guide(description: "run: only when this changed since the last time, at no cost otherwise. mail and messages need those sources on in Settings") public var watch: ScheduleWatch?
    @Guide(description: "watch file: the absolute path. mail, messages: words to match, omit for any. calendar with lead: words in the event's title or location") public var query: String?
    @Guide(description: "watch calendar: run this many minutes before a matching event starts, instead of when the calendar changes") public var lead: Int?
    @Guide(description: "run: mac waits for the Mac, even waking it. anywhere runs on the Mac when it is awake and otherwise on the iPhone. Default mac") public var location: ScheduleWhere?
    @Guide(description: "run: always tells the user the result, worth_it only when it matters, silent never. Default always") public var notify: ScheduleNotify?
    @Guide(description: "run: most minutes one run may take. Above 10 it works as a long job") public var minutes: Int?
    @Guide(description: "run: most output tokens one run may use") public var tokens: Int?
    @Guide(description: "run: how many times to try again after a failed run, up to 5") public var retries: Int?
}

/// Rick's own reminders, follow-ups and routines, which are all one thing: something at a time. A reminder or follow-up is reversible and Rick's own, so it runs without a card when the user asked in their last message
/// and can be undone; one that runs a prompt does so by itself later, so it shows its whole card every time.
public struct ScheduleTool: Tool, ReadOnlyCall {
    public let name = "schedule"
    public let description = "Rick's notices, follow-ups and jobs at a time; 'remind me to X' is reminders, a timer is system. add makes one; others need an id."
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
    static let allowLimit = 5
    /// Tools whose actions a routine may be pre-allowed while the person is away. The rest either ask every time or never run low-risk, such as shell, mail and computer use.
    public static let allowable: Set<String> = ["files", "calendar", "reminders", "contacts", "clipboard", "notify", "apps", "web", "memory", "browse", "shortcuts", "card", "board", "brief", "task", "generate_image", "personal"]

    /// Throws for a name whose tool Rick does not have, or that cannot be allowed unattended. What is allowed covers only low-risk actions: reads and changes Rick can undo.
    public static func checkAllowed(_ names: [String]) throws {
        let unknown = names.filter { !allowable.contains(String($0.prefix { $0 != "." })) }
        guard unknown.isEmpty else {
            throw ChatError.invalidRequest("allow cannot include \(unknown.joined(separator: ", ")): it is not a tool whose low-risk actions a routine can be allowed. Use names like files.write, calendar.create or web.search; shell, mail, messages and computer use are never pre-allowed.")
        }
    }
    static let routineWarning = "Routines run with nobody watching, so anything that asks for approval waits for the user's answer on the Mac or the iPhone, and is declined if none comes in time; the run says which action. Tell the user this once, and offer to run it once now: schedule run_now, or Run now in the Routines tab."
    static let unattended = "It runs on its own with Rick's usual tools. Anything that needs an approval waits for you on the Mac or iPhone, and is declined if no answer comes."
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

    public func isReadOnly(_ a: ScheduleArguments) -> Bool { a.action == .list || a.action == .runs }

    public func call(arguments a: ScheduleArguments) async throws -> String {
        let (made, edited) = (Planned<ScheduleRequest>(), Planned<ScheduleEdit>())
        return try await gate.run(name, a.action.rawValue, Page.clip(a.title.nonEmpty ?? a.note.nonEmpty ?? a.id ?? "", 60), ask: { try await ask(a, made, edited) }) {
            switch a.action {
            case .list: return try await list()
            case .cancel: return try await cancel(a)
            case .runs: return try await runs(a)
            case .enable, .disable: return try await switchRoutine(a)
            case .run_now: return try await runNow(a)
            case .edit: return try await edit(a, edited.take())
            case .add:
                let added = try await service.add(try made.take())
                await gate.keepUndo(name, "Schedule \(Page.clip(added.title.nonEmpty ?? added.kind.rawValue, 60))", .cancelScheduled(id: added.id))
                show(added, added.kind == .routine ? String(localized: "Rick will run: \(Page.clip(added.title, 80))", comment: "Headline of a card for a routine that was just set up") : String(localized: "Reminder set: \(Page.clip(added.title, 80))", comment: "Headline of a card for a reminder that was just set"), undoable: true)
                return confirmation(added)
            }
        }
    }

    // MARK: asking

    private func ask(_ a: ScheduleArguments, _ planned: Planned<ScheduleRequest>, _ edited: Planned<ScheduleEdit>) async throws -> Ask? {
        switch a.action {
        case .list, .runs: return nil
        case .enable, .disable:
            let found = try await item(a)
            guard a.action == .enable else { return Ask("Switch off \(noun(found)) “\(Page.clip(found.title, 120))”", .reversibleWrite, workspace: yours(found)) }
            return found.kind == .routine
                ? Ask("Switch on routine “\(Page.clip(found.title, 120))”\n\(whenText(found))\n\n\(Self.unattended)", .system, askEveryTime: true)
                : Ask("Switch on \(noun(found)) “\(Page.clip(found.title, 120))”\n\(whenText(found))", .reversibleWrite, workspace: yours(found))
        case .run_now:
            let found = try await routine(a)
            return Ask("Run routine “\(Page.clip(found.title, 120))” once now. Anything it needs approval for asks you.", .reversibleWrite)
        case .edit:
            let found = try await item(a)
            let change = edited.keep(try editRequest(a))
            var lines: [String] = []
            if let title = change.title { lines.append("Name: \(title)") }
            if let when = a.when.nonEmpty { lines.append("When: \(when)" + (a.repeats.map { " (\($0.rawValue))" } ?? "")) }
            else if let repeats = a.repeats { lines.append("Repeats: \(repeats.rawValue)") }
            if let note = change.note { lines.append((found.kind == .routine ? "Prompt:\n" : "Note: ") + note) }
            let head = "Edit \(noun(found)) “\(Page.clip(found.title, 120))”\n" + lines.joined(separator: "\n")
            return found.kind == .routine ? Ask(head + "\n\n" + Self.unattended, .system, askEveryTime: true) : Ask(head, .reversibleWrite, workspace: yours(found))
        case .add:
            let made = planned.keep(try request(a))
            let entry = try service.plan(made)
            guard made.kind == .routine else {
                let wanted = SubAgentContext.tapped || (made.kind == .remind && Self.asksForReminder(userWords))
                return Ask((made.kind == .remind ? "Remind you: \(Page.clip(entry.title, 120))" : "Follow up in this chat") + "\n" + whenText(entry), .reversibleWrite, workspace: wanted)
            }
            let away = made.allow.isEmpty ? "" : "\nAllowed while you are away: \(made.allow.joined(separator: ", ")). Only low-risk actions are covered.\n"
            return Ask("Add routine “\(entry.title)”\n\(whenText(entry))\(optionLines(made.options))\nPrompt:\n\(made.note)\n\(away)\n\(Self.unattended)", .system, askEveryTime: true)
        case .cancel:
            let found = try await item(a)
            return Ask("Cancel \(noun(found)) “\(Page.clip(found.title, 120))”", found.kind == .routine ? .destructive : .reversibleWrite, workspace: yours(found))
        }
    }

    /// The choices that differ from the defaults, one line each, so the card shows what the routine will do besides its words.
    private func optionLines(_ options: RoutineOptions) -> String {
        var lines: [String] = []
        if options.location == .anyDevice { lines.append("Runs on: the Mac, or the iPhone when the Mac is asleep") }
        if options.notify != .always { lines.append("Tells you: " + (options.notify == .worthIt ? "only when it matters" : "never")) }
        if let minutes = options.minutes { lines.append("Time limit: \(minutes) minutes") }
        if let tokens = options.tokens { lines.append("Token limit: \(tokens.formatted())") }
        if options.retries > 0 { lines.append("Retries after a failure: \(options.retries)") }
        return lines.isEmpty ? "" : "\n" + lines.joined(separator: "\n")
    }

    /// A tap on a reminder or follow-up is the person's own change to something they can undo. A routine runs a prompt later, so it is never covered.
    private func yours(_ entry: ScheduleEntry) -> Bool { SubAgentContext.tapped && entry.kind != .routine }

    // MARK: acting

    private func noun(_ entry: ScheduleEntry) -> String { entry.kind == .routine ? "routine" : entry.kind == .remind ? "reminder" : "follow-up" }

    private func request(_ a: ScheduleArguments) throws -> ScheduleRequest {
        let kind: ScheduleRequest.Kind = switch a.does { case .follow_up?: .followUp; case .run?: .routine; default: .remind }
        let note = a.note.nonEmpty ?? ""
        switch kind {
        case .remind: guard a.title.nonEmpty != nil else { throw ChatError.invalidRequest("Give title, the words of the reminder.") }
        case .followUp: guard !note.isEmpty else { throw ChatError.invalidRequest("Give note, what to do when you continue.") }
        case .routine: guard a.title.nonEmpty != nil, !note.isEmpty else { throw ChatError.invalidRequest("Give title and note: the name and what to do each time.") }
        }
        guard a.watch == nil || kind == .routine else { throw ChatError.invalidRequest("watch only applies to a run: it decides whether the prompt runs each time.") }
        guard a.lead == nil || a.watch == .calendar else { throw ChatError.invalidRequest("lead goes with watch calendar.") }
        guard kind == .routine || (a.location == nil && a.notify == nil && a.minutes == nil && a.tokens == nil && a.retries == nil) else { throw ChatError.invalidRequest("location, notify, minutes, tokens and retries only apply to a run.") }
        let options = RoutineOptions(location: a.location == .anywhere ? .anyDevice : .needsMac, notify: a.notify.map { $0 == .worth_it ? .worthIt : RoutineNotify(rawValue: $0.rawValue) ?? .always } ?? .always,
                                     tokens: a.tokens, minutes: a.minutes, retries: a.retries ?? 0)
        return ScheduleRequest(kind: kind, title: a.title.nonEmpty ?? "", note: note, when: try moment(a.when), repeats: try a.repeats == .once ? nil : repetition(a), allow: kind == .routine ? try allowances(a) : [],
                               check: a.watch.map { ScheduleCheck(watch: $0, query: a.query.nonEmpty, lead: a.lead) }, options: options)
    }

    /// The `tool.action` names the model proposed, checked so what the card shows is what is stored.
    private func allowances(_ a: ScheduleArguments) throws -> [String] {
        let names = (a.allow.nonEmpty ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard names.count <= Self.allowLimit, names.allSatisfy({ $0.wholeMatch(of: /[a-z0-9_]+\.[a-z0-9_]+/) != nil }) else {
            throw ChatError.invalidRequest("allow takes up to \(Self.allowLimit) names like files.write, separated by commas.")
        }
        try Self.checkAllowed(names)
        return names
    }

    /// The words `RoutineBackedScheduling` reads for a repeat.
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
        if let tree = try? WidgetTree.notice(String(localized: "Cancelled: \(Page.clip(gone.title, 80))", comment: "Card line after a reminder or routine was cancelled"), tone: .neutral) { gate.attach(tree, fallback: said) }
        return said
    }

    /// The item the call names. Throws when there is none, so a write on an unknown id is refused before the gate decides what it is.
    private func item(_ a: ScheduleArguments) async throws -> ScheduleEntry {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let found = try await service.entry(id) else { throw ChatError.invalidRequest("No schedule item with id \(id).") }
        return found
    }

    static let needsRoutine = "Give id from list: run_now only starts an existing routine. To set a new reminder or timer, call add with when."

    private func routine(_ a: ScheduleArguments) async throws -> ScheduleEntry {
        guard a.id.nonEmpty != nil else { throw ChatError.invalidRequest(Self.needsRoutine) }
        let found = try await item(a)
        guard found.kind == .routine else { throw ChatError.invalidRequest("Only a routine that does something each time can run now. \(found.id) is a \(noun(found)).") }
        return found
    }

    private func runs(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let runs = try await service.runs(of: id) else { throw ChatError.invalidRequest("Nothing scheduled has the id \(id).") }
        guard !runs.isEmpty else { return "\(id) has not come up yet." }
        return runs.map { "\(calendar.compact($0.at)) | \(Page.clip($0.result, 200))" + ($0.taskID.map { " | task \($0)" } ?? "") }.joined(separator: "\n")
    }

    private func switchRoutine(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let found = try await service.setEnabled(id, a.action == .enable) else { throw ChatError.invalidRequest("Nothing scheduled has the id \(id).") }
        show(found, a.action == .enable ? String(localized: "Switched on: \(Page.clip(found.title, 80))", comment: "Headline of a routine card after it was switched on") : String(localized: "Switched off: \(Page.clip(found.title, 80))", comment: "Headline of a routine card after it was switched off"))
        return "\(noun(found).capitalized) \(found.id) is \(a.action == .enable ? "on" : "off"): \(Page.clip(found.title, 80)).\n" + whenText(found)
    }

    private func runNow(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest(Self.needsRoutine) }
        guard let started = try await service.runNow(id) else { throw ChatError.invalidRequest("Nothing scheduled has the id \(id).") }
        return "Started task \(started.id) from routine \(id). Tell the user, and carry on."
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
        show(found, String(localized: "Updated: \(Page.clip(found.title, 80))", comment: "Headline of a routine card after it was edited"))
        return "\(noun(found).capitalized) \(found.id) updated: \(Page.clip(found.title, 80)).\n" + whenText(found)
    }

    private func confirmation(_ entry: ScheduleEntry) -> String {
        let head = switch entry.kind {
        case .remind: "Reminder \(entry.id) set: \(Page.clip(entry.title, 120))."
        case .followUp: "Follow-up \(entry.id) set. This chat continues then. Tell the user, then end your reply."
        case .routine: "Routine \(entry.id) added: \(Page.clip(entry.title, 80))."
        }
        return head + "\n" + whenText(entry) + (entry.kind == .routine ? "\n" + Self.routineWarning : "")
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

    /// Shows a reminder or routine as a card the person edits in place: the repeat is a choice, on and off is a button, and each runs `schedule` straight from the card, asked and audited like the model's own call.
    /// A fresh one can be undone for a minute. Edit hands the change to the model. It is small enough for the pill, and never fails the change it reports.
    private func show(_ entry: ScheduleEntry, _ headline: String, undoable: Bool = false) {
        guard entry.kind != .followUp, let tree = try? routineCard(entry, headline, undoable: undoable) else { return }
        gate.attach(tree, fallback: headline + "\n" + whenText(entry))
    }

    private func routineCard(_ entry: ScheduleEntry, _ headline: String, undoable: Bool) throws -> WidgetTree {
        var card = WidgetNode(.callout, text: headline)
        card.tone = entry.enabled ? .success : .neutral
        card.symbol = entry.kind == .routine ? "sparkles" : "bell"

        var when = WidgetNode(.text, text: Page.clip((entry.next.first.map { calendar.compact($0) } ?? "no next time") + (entry.summary.isEmpty ? "" : " · " + entry.summary), 59))
        when.style = .caption

        var repeats = WidgetNode(.choice)
        repeats.name = "repeats"
        repeats.mode = .segments
        repeats.items = Self.patterns.map { WidgetNode.Item(title: $0.rawValue) }
        repeats.value = Self.patterns.firstIndex(of: entry.repeats ?? .once).map(Double.init)
        repeats.run = act("edit", entry.id, ["repeats": .text(WidgetAction.valueToken)])

        var edit = WidgetNode(.button, text: String(localized: "Edit", comment: "Button on a routine card that asks Rick to change it"))
        edit.action = "edit"
        edit.payload = ["id": entry.id]
        var power = WidgetNode(.button, text: entry.enabled ? String(localized: "Switch off", comment: "Button on a routine card") : String(localized: "Switch on", comment: "Button on a routine card"))
        power.action = "power"
        power.run = act(entry.enabled ? "disable" : "enable", entry.id)
        var buttons = [edit, power]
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
