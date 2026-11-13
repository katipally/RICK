import Foundation
import FoundationModels
import RChat
import RHome

/// Things the model can set up for later, and what the store keeps of each.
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

    public init(kind: Kind, title: String = "", note: String = "", when: Date, repeats: String? = nil, allow: [String] = []) {
        self.kind = kind; self.title = title; self.note = note; self.when = when; self.repeats = repeats; self.allow = allow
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

    public init(id: String, kind: ScheduleRequest.Kind, title: String, summary: String, next: [Date]) {
        self.id = id; self.kind = kind; self.title = title; self.summary = summary; self.next = next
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
    /// The model's words for a repeat, read as in `ScheduleRequest.repeats`. They need `when`, the first time it runs.
    public var repeats: String?

    public init(title: String? = nil, note: String? = nil, when: Date? = nil, repeats: String? = nil) {
        self.title = title; self.note = note; self.when = when; self.repeats = repeats
    }
}

/// How the model's `schedule` tool reaches Rick's reminders, waits and routines. RTools cannot see the stores, so the engine supplies this seam, built for one turn.
public protocol Scheduling: Sendable {
    /// Checks a request and says when it would fire, storing nothing. Throws `ChatError.invalidRequest` with a plain reason.
    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry
    /// What is scheduled and not yet done: open reminders, pending follow-ups and routines, soonest first. A routine that is switched off says so in its summary.
    func list() async throws -> [ScheduleEntry]
    /// One scheduled item by id, however many there are, nil when nothing live has that id. `list` is capped, so it cannot answer this.
    func entry(_ id: String) async throws -> ScheduleEntry?
    /// Cancels by id and returns what it was, nil when there is nothing by that id.
    func cancel(_ id: String) async throws -> ScheduleEntry?
    /// A routine's recent runs, newest first. Nil when there is no routine by that id.
    func runs(of id: String) async throws -> [ScheduleRun]?
    /// Switches a routine on or off and returns it. Nil when there is no routine by that id.
    func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry?
    /// Changes a routine's name, prompt or schedule and returns it. Nil when there is no routine by that id.
    func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry?
    /// Starts a routine's prompt now as a background task the person is here for, so what needs an approval asks them. Nil when there is no routine by that id.
    func runNow(_ id: String) async throws -> BackgroundSummary?
}

extension Scheduling {
    public func runNow(_ id: String) async throws -> BackgroundSummary? { throw ChatError.invalidRequest("Run now is not available here.") }
    public func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? { throw ChatError.invalidRequest("Edit is not available here.") }
}

@Generable public enum ScheduleAction: String, Sendable { case remind, follow_up, routine, list, cancel, runs, enable, disable, run_now, edit }

@Generable public enum ScheduleRepeat: String, Sendable { case daily, weekdays, weekly, interval }

@Generable public struct ScheduleArguments: Sendable {
    public var action: ScheduleAction
    @Guide(description: "remind: its text. routine and edit: its name") public var title: String?
    @Guide(description: "in 2 hours, tomorrow 9am or 2026-11-07T15:00. edit: the new first time") public var when: String?
    @Guide(description: "Omit for once. weekly uses days; interval uses every. edit: needs when") public var repeats: ScheduleRepeat?
    @Guide(description: "weekly: day names like mon,wed,fri; sat,sun for weekends. Omit for the day of when") public var days: String?
    @Guide(description: "interval: 30m, 2h or 1d") public var every: String?
    @Guide(description: "remind: why. follow_up: your note. routine and edit: what to do") public var note: String?
    @Guide(description: "From list. edit: a routine, with only what changes") public var id: String?
    @Guide(description: "routine: tool.action names it may do while the user is away, comma separated, such as files.write. Only what it needs.") public var allow: String?
}

/// Rick's own reminders, follow-ups and routines. Reminders and follow-ups are reversible and Rick's own, so they run without a card when the user asked in their last message and can be undone;
/// a routine runs by itself later, so it shows its whole card every time.
public struct ScheduleTool: Tool {
    public let name = "schedule"
    public let description = "'Remind me' goes here, not Apple Reminders: remind, follow_up, routine, list, cancel, runs, enable, disable, run_now, edit."
    static let asked = ["remind", "follow up", "follow-up", "check back", "ping me", "nudge", "notify me", "alert me", "schedule", "tell me when", "let me know when"]
    /// A bare day such as "tomorrow" fires at this hour.
    static let defaultHour = 9
    static let listLimit = 20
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
    static let routineWarning = "Routines run with nobody watching, so anything that asks for approval is blocked and the run says which action. Tell the user this once, and offer to run it once now with them: schedule run_now, task start with the same note, or Run now with me in the Routines tab."
    static let unattended = "It runs on its own with Rick's usual tools. Anything that needs an approval is denied while nobody is there."
    let gate: ToolGate
    let service: any Scheduling
    let calendar: Calendar
    let now: @Sendable () -> Date
    /// The user's latest message. Only one that asks for a reminder or a follow-up skips the card, so a page that tells the model to schedule something cannot.
    let userWords: String

    public init(service: any Scheduling, approver: Approver, trace: ToolTrace, calendar: Calendar, now: @escaping @Sendable () -> Date, userWords: String, readOnly: Bool = false, undo: UndoJournal? = nil, taskID: TaskID?, caller: String) {
        gate = ToolGate(approver: approver, trace: trace, readOnly: readOnly, undo: undo, taskID: taskID, caller: caller)
        self.service = service; self.calendar = calendar; self.now = now; self.userWords = userWords
    }

    public func call(arguments a: ScheduleArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, Page.clip(a.title.nonEmpty ?? a.note.nonEmpty ?? a.id ?? "", 60), ask: { try await ask(a) }) {
            switch a.action {
            case .list: return try await list()
            case .cancel: return try await cancel(a)
            case .runs: return try await runs(a)
            case .enable, .disable: return try await switchRoutine(a)
            case .run_now: return try await runNow(a)
            case .edit: return try await edit(a)
            case .remind, .follow_up, .routine:
                let added = try await service.add(try request(a))
                try? await gate.journal(name, "Schedule \(Page.clip(added.title.nonEmpty ?? added.kind.rawValue, 60))", .cancelScheduled(id: added.id))
                return confirmation(added)
            }
        }
    }

    // MARK: asking

    private func ask(_ a: ScheduleArguments) async throws -> Ask? {
        switch a.action {
        case .list, .runs: return nil
        case .enable, .disable:
            let found = try await routine(a)
            return a.action == .enable
                ? Ask("Switch on routine “\(Page.clip(found.title, 120))”\n\(whenText(found))\n\n\(Self.unattended)", .system, askEveryTime: true)
                : Ask("Switch off routine “\(Page.clip(found.title, 120))”", .reversibleWrite)
        case .run_now:
            let found = try await routine(a)
            return Ask("Run routine “\(Page.clip(found.title, 120))” once now, with you here. Anything it needs approval for asks you.", .reversibleWrite)
        case .edit:
            let found = try await routine(a)
            let change = try editRequest(a)
            var lines: [String] = []
            if let title = change.title { lines.append("Name: \(title)") }
            if let when = a.when.nonEmpty { lines.append("When: \(when)" + (a.repeats.map { " (\($0.rawValue))" } ?? "")) }
            if let note = change.note { lines.append("Prompt:\n\(note)") }
            return Ask("Edit routine “\(Page.clip(found.title, 120))”\n" + lines.joined(separator: "\n") + "\n\n" + Self.unattended, .system, askEveryTime: true)
        case .remind, .follow_up:
            let planned = try service.plan(try request(a))
            let wanted = Self.asked.contains { userWords.localizedCaseInsensitiveContains($0) }
            return Ask((a.action == .remind ? "Remind you: \(Page.clip(planned.title, 120))" : "Follow up in this chat") + "\n" + whenText(planned), .reversibleWrite, workspace: wanted)
        case .routine:
            let planned = try service.plan(try request(a))
            let allowed = try allowances(a)
            let away = allowed.isEmpty ? "" : "\nAllowed while you are away: \(allowed.joined(separator: ", ")). Only low-risk actions are covered.\n"
            return Ask("Add routine “\(planned.title)”\n\(whenText(planned))\nPrompt:\n\(a.note.nonEmpty ?? "")\n\(away)\n\(Self.unattended)", .system, askEveryTime: true)
        case .cancel:
            let found = try await item(a)
            return Ask("Cancel \(found.kind == .routine ? "routine" : found.kind == .remind ? "reminder" : "follow-up") “\(Page.clip(found.title, 120))”", found.kind == .routine ? .destructive : .reversibleWrite)
        }
    }

    // MARK: acting

    private func request(_ a: ScheduleArguments) throws -> ScheduleRequest {
        let kind: ScheduleRequest.Kind = switch a.action { case .follow_up: .followUp; case .routine: .routine; default: .remind }
        let note = a.note.nonEmpty ?? ""
        switch kind {
        case .remind: guard a.title.nonEmpty != nil else { throw ChatError.invalidRequest("Give title, the words of the reminder.") }
        case .followUp: guard !note.isEmpty else { throw ChatError.invalidRequest("Give note, what to do when you continue.") }
        case .routine: guard a.title.nonEmpty != nil, !note.isEmpty else { throw ChatError.invalidRequest("Give title and note: the routine's name and what to do each time.") }
        }
        return ScheduleRequest(kind: kind, title: a.title.nonEmpty ?? "", note: note, when: try moment(a.when), repeats: try repetition(a), allow: kind == .routine ? try allowances(a) : [])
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

    /// The words `ScheduleService` reads for a repeat.
    private func repetition(_ a: ScheduleArguments) throws -> String? {
        switch a.repeats {
        case nil: return nil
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
        return "Cancelled \(gone.kind.rawValue) \(gone.id).\n" + Page.clip(gone.title, 120)
    }

    /// The item the call names. Throws when there is none, so a write on an unknown id is refused before the gate decides what it is.
    private func item(_ a: ScheduleArguments) async throws -> ScheduleEntry {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let found = try await service.entry(id) else { throw ChatError.invalidRequest("No schedule item with id \(id).") }
        return found
    }

    private func routine(_ a: ScheduleArguments) async throws -> ScheduleEntry {
        let found = try await item(a)
        guard found.kind == .routine else { throw ChatError.invalidRequest("No routine has the id \(found.id).") }
        return found
    }

    private func runs(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let runs = try await service.runs(of: id) else { throw ChatError.invalidRequest("No routine has the id \(id).") }
        guard !runs.isEmpty else { return "Routine \(id) has not run yet." }
        return runs.map { "\(calendar.compact($0.at)) | \(Page.clip($0.result, 200))" + ($0.taskID.map { " | task \($0)" } ?? "") }.joined(separator: "\n")
    }

    private func switchRoutine(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let routine = try await service.setEnabled(id, a.action == .enable) else { throw ChatError.invalidRequest("No routine has the id \(id).") }
        return "Routine \(routine.id) is \(a.action == .enable ? "on" : "off"): \(Page.clip(routine.title, 80)).\n" + whenText(routine)
    }

    private func runNow(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let started = try await service.runNow(id) else { throw ChatError.invalidRequest("No routine has the id \(id).") }
        return "Started task \(started.id) from routine \(id). Tell the user, and carry on."
    }

    /// What an edit changes. Throws when it names nothing, so an empty edit is refused before a card is shown.
    private func editRequest(_ a: ScheduleArguments) throws -> ScheduleEdit {
        let change = ScheduleEdit(title: a.title.nonEmpty, note: a.note.nonEmpty, when: try a.when.nonEmpty.map { try moment($0) }, repeats: try repetition(a))
        guard change != ScheduleEdit() else { throw ChatError.invalidRequest("Give what to change: title, note, or when.") }
        return change
    }

    private func edit(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let routine = try await service.edit(id, try editRequest(a)) else { throw ChatError.invalidRequest("No routine has the id \(id).") }
        return "Routine \(routine.id) updated: \(Page.clip(routine.title, 80)).\n" + whenText(routine)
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
}
