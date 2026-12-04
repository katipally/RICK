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
    /// A once reminder that is a timer: it is read aloud when it ends, and `system` lists it.
    public var timer: Bool
    /// A routine's place, budget, notify and retry choices. Which model runs it is not here: that is the person's own choice, made in the app.
    public var options: RoutineOptions

    public init(kind: Kind, title: String = "", note: String = "", when: Date, repeats: String? = nil, timer: Bool = false, options: RoutineOptions = RoutineOptions()) {
        self.kind = kind; self.title = title; self.note = note; self.when = when; self.repeats = repeats; self.timer = timer; self.options = options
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
    /// The shape of its repeat, `once` or nil when it does not. Interval and custom day sets read as `interval` and `weekly`.
    public var repeats: ScheduleRepeat?
    public var enabled: Bool
    /// The routine's file, relative to Rick's folder. Nil for a reminder, a follow-up and a routine Rick keeps for itself.
    public var file: String?

    public init(id: String, kind: ScheduleRequest.Kind, title: String, summary: String, next: [Date], isTimer: Bool = false, repeats: ScheduleRepeat? = nil, enabled: Bool = true, file: String? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.summary = summary; self.next = next; self.isTimer = isTimer; self.repeats = repeats; self.enabled = enabled; self.file = file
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
    /// A routine's file: its path, hash and text, and what is wrong with it. Nil when nothing has that id.
    func readFile(_ id: String) async throws -> RoutineFileSnapshot?
    /// Checks the text of a routine file, new or replacing `id`, and works out what it would change. Stores nothing. Throws what is wrong with it, with line numbers.
    func planFile(_ text: String, replacing id: String?) async throws -> RoutineFilePlan
    /// Stores a planned file. Where only a proposal can be made, as on the phone, the outcome says it is waiting for the Mac.
    func writeFile(_ plan: RoutineFilePlan) async throws -> RoutineFileOutcome
    /// False where routine files live on another device, as on the phone: a write is a proposal the Mac applies, and shell steps and allow entries are approved there.
    var savesRoutineFiles: Bool { get }
}

extension Scheduling {
    public var savesRoutineFiles: Bool { true }
    public func runNow(_ id: String) async throws -> BackgroundSummary? { throw ChatError.invalidRequest("Run now is not available here.") }
    public func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? { throw ChatError.invalidRequest("Edit is not available here.") }
    public func readFile(_ id: String) async throws -> RoutineFileSnapshot? { throw ChatError.invalidRequest("Routine files are not available here.") }
    public func planFile(_ text: String, replacing id: String?) async throws -> RoutineFilePlan { throw ChatError.invalidRequest("Routine files are not available here.") }
    public func writeFile(_ plan: RoutineFilePlan) async throws -> RoutineFileOutcome { throw ChatError.invalidRequest("Routine files are not available here.") }
}

@Generable public enum ScheduleAction: String, Sendable { case add, list, cancel, runs, enable, disable, run_now, edit, read, write }

/// What an added item does when its time comes. A routine is a file, so `write` makes one, not `add`.
@Generable public enum ScheduleDoes: String, Sendable { case remind, follow_up }

@Generable public enum ScheduleRepeat: String, Sendable { case once, daily, weekdays, weekly, interval }

@Generable public struct ScheduleArguments: Sendable {
    @Guide(description: "add for a reminder or follow-up, even in 10 minutes. Routines: read, then write") public var action: ScheduleAction
    @Guide(description: "default remind; follow_up continues chat") public var does: ScheduleDoes?
    @Guide(description: "reminder text") public var title: String?
    @Guide(description: "in 10 minutes, tomorrow 9am or 2026-11-07T15:00") public var when: String?
    @Guide(description: "Omit for once. Mondays 9am: weekly, days mon, when Monday 9am. interval uses every") public var repeats: ScheduleRepeat?
    @Guide(description: "weekly: mon,wed,fri. Omit for when's day") public var days: String?
    @Guide(description: "30m, 2h or 1d") public var every: String?
    @Guide(description: "remind: why. follow_up: your note. edit: what to do") public var note: String?
    @Guide(description: "From list. read, write: the routine. write without it makes a new one") public var id: String?
    @Guide(description: "write: the whole routine file, frontmatter then prompt. Read it first") public var text: String?
}

/// Rick's own reminders, follow-ups and routines, which are all one thing: something at a time. A reminder or follow-up is reversible and Rick's own, so it runs without a card when the user asked in their last message
/// and can be undone. A routine is a file the model reads and writes whole; it runs a prompt, and maybe commands, by itself later, so a write shows its diff on a card every time.
public struct ScheduleTool: Tool, ReadOnlyCall {
    public let name = "schedule"
    public let description = "Notices, follow-ups and routine files at a time; 'remind me to X' is reminders, a timer is system. Routines: read, then write."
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
    /// The most lines of a change a card shows.
    static let diffLines = 80
    static let byRoutine = "A routine cannot change routines. Tell the user instead."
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

    public func isReadOnly(_ a: ScheduleArguments) -> Bool { [.list, .runs, .read].contains(a.action) }

    public func call(arguments a: ScheduleArguments) async throws -> String {
        let (made, edited, filed) = (Planned<ScheduleRequest>(), Planned<ScheduleEdit>(), Planned<RoutineFilePlan>())
        return try await gate.run(name, a.action.rawValue, Page.clip(a.title.nonEmpty ?? a.note.nonEmpty ?? a.id ?? "", 60), ask: { try await ask(a, made, edited, filed) }) {
            switch a.action {
            case .list: return try await list()
            case .read: return try await read(a)
            case .write: return try await write(try filed.take())
            case .cancel: return try await cancel(a)
            case .runs: return try await runs(a)
            case .enable, .disable: return try await switchRoutine(a)
            case .run_now: return try await runNow(a)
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

    private func ask(_ a: ScheduleArguments, _ planned: Planned<ScheduleRequest>, _ edited: Planned<ScheduleEdit>, _ filed: Planned<RoutineFilePlan>) async throws -> Ask? {
        switch a.action {
        case .list, .runs, .read: return nil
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
            guard found.kind != .routine else {
                throw ChatError.invalidRequest(found.file != nil ? "That routine is a file. Use read, then write with its id." : "Rick keeps that routine for itself, so it cannot be edited. Cancel it, or leave it.")
            }
            let change = edited.keep(try editRequest(a))
            var lines: [String] = []
            if let title = change.title { lines.append("Name: \(title)") }
            if let when = a.when.nonEmpty { lines.append("When: \(when)" + (a.repeats.map { " (\($0.rawValue))" } ?? "")) }
            else if let repeats = a.repeats { lines.append("Repeats: \(repeats.rawValue)") }
            if let note = change.note { lines.append("Note: " + note) }
            return Ask("Edit \(noun(found)) “\(Page.clip(found.title, 120))”\n" + lines.joined(separator: "\n"), .reversibleWrite, workspace: yours(found))
        case .add:
            let made = planned.keep(try request(a))
            let entry = try service.plan(made)
            let wanted = SubAgentContext.tapped || (made.kind == .remind && Self.asksForReminder(userWords))
            return Ask((made.kind == .remind ? "Remind you: \(Page.clip(entry.title, 120))" : "Follow up in this chat") + "\n" + whenText(entry), .reversibleWrite, workspace: wanted)
        case .write:
            return Ask(fileCard(filed.keep(try await filePlan(a))), .system, askEveryTime: true)
        case .cancel:
            let found = try await item(a)
            if found.kind == .routine, gate.caller == "routine" { throw ChatError.invalidRequest(Self.byRoutine) }
            if found.kind == .routine, found.file != nil, !service.savesRoutineFiles { throw ChatError.invalidRequest("Removing a routine file happens on the Mac; ask from the Mac or delete the file there.") }
            let trashed = found.file == nil ? "" : "\nIts file moves to ~/.rick/routines/.trash."
            return Ask("Cancel \(noun(found)) “\(Page.clip(found.title, 120))”" + trashed, found.kind == .routine ? .destructive : .reversibleWrite, workspace: yours(found))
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
        let kind: ScheduleRequest.Kind = a.does == .follow_up ? .followUp : .remind
        let note = a.note.nonEmpty ?? ""
        if kind == .remind { guard a.title.nonEmpty != nil else { throw ChatError.invalidRequest("Give title, the words of the reminder.") } }
        else { guard !note.isEmpty else { throw ChatError.invalidRequest("Give note, what to do when you continue.") } }
        return ScheduleRequest(kind: kind, title: a.title.nonEmpty ?? "", note: note, when: try moment(a.when), repeats: try a.repeats == .once ? nil : repetition(a))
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
        let rows = all.prefix(Self.listLimit).map { "\($0.id) | \(label($0)) | \(Page.clip($0.title, 80)) | \(whenText($0))" }
        return rows.joined(separator: "\n") + (all.count > Self.listLimit ? "\n(+\(all.count - Self.listLimit) more)" : "")
    }

    /// A routine says whether it is a file the model can read and write, or one Rick keeps for itself.
    private func label(_ entry: ScheduleEntry) -> String {
        entry.kind == .routine ? "routine, " + (entry.file == nil ? "kept by Rick" : "file") : entry.kind.rawValue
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
        (entry.kind == .followUp ? "Follow-up \(entry.id) set. This chat continues then. Tell the user, then end your reply." : "Reminder \(entry.id) set: \(Page.clip(entry.title, 120)).") + "\n" + whenText(entry)
    }

    // MARK: routine files

    /// What `write` would store, checked before any card: the text is parsed, its problems come back with line numbers, and a new routine gets its id here so the bytes shown are the bytes saved.
    private func filePlan(_ a: ScheduleArguments) async throws -> RoutineFilePlan {
        guard gate.caller != "routine" else { throw ChatError.invalidRequest(Self.byRoutine) }
        guard let text = a.text, text.nonEmpty != nil else { throw ChatError.invalidRequest("Give text, the whole routine file. Read it first with read and id.") }
        guard text.utf8.count <= RoutineFile.maxBytes else { throw ChatError.invalidRequest("That file is \(text.utf8.count) bytes. A routine file is at most \(RoutineFile.maxBytes / 1024) KB.") }
        let id = a.id.nonEmpty
        // The heartbeat file has no id key, and any other id must name a routine that is a file: writing over a reminder or a routine Rick keeps would turn it into one.
        let heartbeat = id == RoutineFiles.heartbeatID
        if let id, !heartbeat {
            let held = try await service.readFile(id)
            guard held?.text != nil || held?.path != nil else { throw ChatError.invalidRequest("\(id) is not a routine file, so write cannot replace it. list shows which routines are files. Leave id out to make a new one.") }
        }
        let plan = try await service.planFile(heartbeat ? text : Self.settingID(id ?? "r_" + UUID().uuidString.prefix(8).lowercased(), in: text), replacing: id)
        let allow = plan.file.allow
        guard allow.count <= Self.allowLimit, allow.allSatisfy({ $0.wholeMatch(of: /[a-z0-9_]+\.[a-z0-9_]+/) != nil }) else {
            throw ChatError.invalidRequest("allow takes up to \(Self.allowLimit) names like files.write.")
        }
        do { try Self.checkAllowed(allow) } catch ChatError.invalidRequest(let message, let user) {
            let bad = allow.first { !Self.allowable.contains(String($0.prefix { $0 != "." })) }
            let line = bad.flatMap { name in plan.file.text.split(separator: "\n", omittingEmptySubsequences: false).firstIndex { $0.contains(name) } }
            throw ChatError.invalidRequest(line.map { "line \($0 + 1): " + message } ?? message, user: user)
        }
        return plan
    }

    /// Sets the `id:` line of the frontmatter, replacing the one there or adding it before the closing fence, so no line of the frontmatter moves and an error keeps its line number. Text without frontmatter is returned as it is.
    package static func settingID(_ id: String, in text: String) -> String {
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
        let fence: (String) -> Bool = { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "---" }
        guard lines.first.map(fence) == true, let close = lines.dropFirst().firstIndex(where: fence) else { return text }
        if let existing = lines[1..<close].firstIndex(where: { $0.hasPrefix("id:") }) { lines[existing] = "id: " + id } else { lines.insert("id: " + id, at: close) }
        return lines.joined(separator: "\n")
    }

    private func fileCard(_ plan: RoutineFilePlan) -> String {
        let file = plan.file
        let zone = file.zone.flatMap(TimeZone.init(identifier:)) ?? calendar.timeZone
        var lines = [(plan.isNew ? "Create routine" : "Change routine") + " “\(Page.clip(file.name, 120))”",
                     "When: " + file.schedule.summary(in: zone) + (file.check.map { ", only " + $0.summary } ?? "") + optionLines(file.options),
                     "\nChanges:", Self.visible(Self.capped(plan.diff))]
        let commands = file.steps.compactMap { step -> [String]? in
            guard case .run(let command, let cwd, let env, let stdin, _) = step.action else { return nil }
            return [(cwd.map { "in \($0): " } ?? "") + Self.visible(command)]
                + env.sorted { $0.key < $1.key }.map { Self.visible("env \($0.key)=\($0.value.source)") }
                + (stdin.map { [Self.visible("stdin: " + $0.source)] } ?? [])
        }
        if !commands.isEmpty || !file.allow.isEmpty {
            let here = service.savesRoutineFiles
            lines.append(here ? "\nNeeds your approval to run unattended:" : "\nNeeds your approval on the Mac before it runs unattended:")
            lines += commands.enumerated().flatMap { ["\($0.offset + 1). \($0.element[0])"] + $0.element.dropFirst().map { "   " + $0 } }
            if !file.allow.isEmpty { lines.append("Allowed while you are away: \(file.allow.joined(separator: ", ")). Only low-risk actions are covered.") }
            lines.append(here ? "Allowing this card approves exactly these commands and actions. Rick asks again only if the steps or the allow list change, not for a new schedule or prompt."
                              : "Allowing this card saves the file. The shell steps and allow entries are approved on the Mac, which asks before they run.")
        }
        return lines.joined(separator: "\n") + "\n\n" + Self.unattended
    }

    /// The first `diffLines` lines of a change, and how many more there were.
    package static func capped(_ diff: String) -> String {
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.count > diffLines ? lines.prefix(diffLines).joined(separator: "\n") + "\n... and \(lines.count - diffLines) more lines" : diff
    }

    /// Shows characters that draw nothing, such as zero-width and right-to-left controls, as `\u{...}`, so a card cannot disguise what runs.
    package static func visible(_ text: String) -> String {
        text.unicodeScalars.reduce(into: "") { shown, scalar in
            let hidden = scalar != "\n" && scalar != "\t" && [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
            shown += hidden ? "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}" : String(scalar)
        }
    }

    /// The lines that differ between two texts, marked - and +, each change with `context` lines around it and `...` for what is left out. O(N*D) for N lines and D changed ones.
    package static func lineDiff(from old: String, to new: String, context: Int = 2) -> String {
        func lines(_ text: String) -> [Substring] { text.isEmpty ? [] : text.split(separator: "\n", omittingEmptySubsequences: false) }
        let (before, after) = (lines(old), lines(new))
        let change = after.difference(from: before)
        var (gone, added) = (Set<Int>(), Set<Int>())
        for step in change {
            switch step {
            case .remove(let offset, _, _): gone.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var rows: [(mark: String, text: Substring)] = []
        var (o, n) = (0, 0)
        while o < before.count || n < after.count {
            if o < before.count, gone.contains(o) { rows.append(("-", before[o])); o += 1 }
            else if n < after.count, added.contains(n) { rows.append(("+", after[n])); n += 1 }
            else if n < after.count { rows.append((" ", after[n])); o += 1; n += 1 }
            else { break }
        }
        var near = [Bool](repeating: false, count: rows.count)
        for (index, row) in rows.enumerated() where row.mark != " " { for neighbour in max(index - context, 0)...min(index + context, rows.count - 1) { near[neighbour] = true } }
        guard near.contains(true) else { return "(no changes)" }
        var shown: [String] = [], gap = false
        for (index, row) in rows.enumerated() {
            if near[index] { shown.append("\(row.mark) \(row.text)"); gap = false } else if !gap { shown.append("..."); gap = true }
        }
        return shown.joined(separator: "\n")
    }

    /// A path from a snapshot or an outcome as the person would type it: relative to Rick's folder, or already absolute.
    private static func shown(_ path: String) -> String { path.hasPrefix("/") || path.hasPrefix("~") ? path : "~/.rick/" + path }

    private func read(_ a: ScheduleArguments) async throws -> String {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let snapshot = try await service.readFile(id), let text = snapshot.text else {
            throw ChatError.invalidRequest("\(id) has no routine file. A reminder, a follow-up, and a routine marked kept by Rick are not files. list shows which routines are.")
        }
        let summary = snapshot.summary
        var parts = [id]
        if let path = snapshot.path { parts.append(Self.shown(path)) }
        if let hash = snapshot.hash { parts.append("hash " + String(hash.prefix(8))) }
        if summary?.isBroken == true { parts.append("broken") }
        if summary?.needsApproval == true { parts.append("needs approval") }
        let problems = (summary?.issues ?? []).map { "\nline \($0.line.map(String.init) ?? "-"): \($0.message)" }.joined()
        let head = parts.joined(separator: " | ") + problems + "\n---\n"
        let room = gate.window(after: head)
        return head + (text.count <= room ? text : String(text.prefix(room)) + "\n[cut: this file is \(text.count) characters and does not fit here. Do not rewrite it from this. Tell the user to edit the file.]")
    }

    private func write(_ plan: RoutineFilePlan) async throws -> String {
        let before = plan.isNew ? nil : try await service.readFile(plan.id ?? plan.file.id ?? "")?.text
        let outcome = try await service.writeFile(plan)
        await keepUndo(plan, outcome, before: before)
        let entry = try? await service.entry(outcome.id)
        let name = Page.clip(plan.file.name, 80)
        guard outcome.applied else { return "\(outcome.id) is waiting for the Mac to save it. \(outcome.note)" }
        if let tree = try? WidgetTree.notice(String(localized: "Routine saved: \(name)", comment: "Card line after a routine file was written"), tone: .success) { gate.attach(tree, fallback: "Routine saved: \(name)") }
        let saved = "Saved \(outcome.id) at \(outcome.path.map(Self.shown) ?? "~/.rick/routines")." + (entry.map { "\n" + whenText($0) } ?? "")
        let off = entry?.enabled == false ? "\nIt is switched off, so it will not run until the user switches it on (schedule enable)." : ""
        let approved = plan.needsApproval ? "\nIts commands and allowed actions were approved with the card. They ask again only if the steps or the allow list change." : ""
        return saved + off + approved + "\n" + Self.routineWarning
    }

    /// A new routine is undone by cancelling it, which moves its file to the trash. A changed one is undone by putting its old text back, which asks for approval again if it has commands.
    private func keepUndo(_ plan: RoutineFilePlan, _ outcome: RoutineFileOutcome, before: String?) async {
        let summary = "Write routine \(Page.clip(plan.file.name, 60))"
        guard !plan.isNew else { return await gate.keepUndo(name, summary, .cancelScheduled(id: outcome.id)) }
        guard outcome.applied, let before, let path = outcome.path else { return }
        let url = path.hasPrefix("/") || path.hasPrefix("~") ? URL(fileURLWithPath: (path as NSString).expandingTildeInPath) : RickHome.resolved().root.appendingPathComponent(path)
        let saved = FileManager.default.temporaryDirectory.appendingPathComponent("routine-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: saved) }
        do {
            try Data(before.utf8).write(to: saved)
            try await gate.journal(name, summary, .restoreFile(path: url.path, backup: true), backup: saved)
        } catch { RickLog.error("Could not keep an undo for a routine file: \(error.localizedDescription)") }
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
        card.children = [when] + (entry.kind == .routine ? [] : [repeats]) + [WidgetNode(.row, children: buttons)]
        return try WidgetTree(root: card)
    }
}
