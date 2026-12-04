import RChat
import REngine
import RStore
import SwiftUI

/// Where a snoozed reminder comes back.
enum SnoozeChoice: CaseIterable, Identifiable {
    case quarterHour, hour, tomorrow
    var id: Self { self }

    var label: String {
        switch self {
        case .quarterHour: String(localized: "In 15 minutes")
        case .hour: String(localized: "In 1 hour")
        case .tomorrow: String(localized: "Tomorrow morning")
        }
    }

    /// Tomorrow morning is 9:00 the next day in `calendar`.
    func until(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .quarterHour: now.addingTimeInterval(900)
        case .hour: now.addingTimeInterval(3600)
        case .tomorrow: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: 1, to: now) ?? now) ?? now.addingTimeInterval(86_400)
        }
    }
}

/// Everything Rick does at a set time, a page at a time so thousands of reminders cost no more than a screenful: what is due, what is coming (routines that repeat among it) and what is finished.
@MainActor @Observable
final class RoutinesModel {
    struct Bucket: Equatable {
        var items: [Routine] = []
        var total = 0
        var hasMore: Bool { items.count < total }
    }

    static let pageSize = 50
    private(set) var due = Bucket()
    private(set) var upcoming = Bucket()
    private(set) var finished = Bucket()
    private(set) var loaded = false
    /// Results of runs nobody has looked at yet, on any device.
    private(set) var unread = 0
    var error: String?
    /// The routine last started with the person here, for the pane to say so.
    private(set) var started: String?
    static let historyLimit = 10
    /// How long "Started" stays up before they clear themselves.
    var noticeLifetime = Duration.seconds(12)
    @ObservationIgnored private var expiry: Task<Void, Never>?
    let store: RoutineStore?
    private let delegate: () -> (any TaskDelegating)?
    /// Ends the chat or task a removed follow-up was holding, so it does not wait for good.
    private let release: (TaskID) async -> Void
    /// Asks the engine to approve a routine file's shell steps and allowances as they are now.
    private let approveFile: (String) async throws -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var loading: Set<RoutineStore.Scope> = []

    init(store: RoutineStore?, delegate: @escaping () -> (any TaskDelegating)? = { nil }, release: @escaping (TaskID) async -> Void = { _ in }, approveFile: @escaping (String) async throws -> Void = { _ in }, now: @escaping () -> Date = { Date() }) {
        self.store = store; self.delegate = delegate; self.release = release; self.approveFile = approveFile; self.now = now
    }

    /// Every routine on screen, due first.
    var routines: [Routine] { due.items + upcoming.items + finished.items }
    var isEmpty: Bool { due.total + upcoming.total + finished.total == 0 }
    /// Only a load that came back empty says nothing is scheduled; before it, and while a refresh runs over rows already shown, the last list stays.
    var showsEmptyState: Bool { loaded && isEmpty }
    /// The soonest time an upcoming item comes due, which moves it to Due with no event to say so.
    var nextDueAt: Date? { upcoming.items.lazy.filter(\.enabled).compactMap(\.nextAt).first }

    func bucket(_ scope: RoutineStore.Scope) -> Bucket {
        switch scope { case .due: due; case .upcoming: upcoming; case .finished: finished }
    }

    /// Reads again what is on screen: the first page of each part, or as many rows as were already loaded, so a change does not scroll the list back. O(rows shown), compared in O(rows shown).
    func load() async {
        guard let store else { loaded = true; return }
        let moment = now()
        do {
            let counts = try await store.counts(now: moment)
            async let due = fetch(.due, total: counts.due, at: moment), upcoming = fetch(.upcoming, total: counts.upcoming, at: moment), finished = fetch(.finished, total: counts.finished, at: moment)
            let (newDue, newUpcoming, newFinished) = try await (due, upcoming, finished)
            // An @Observable setter notifies even for an equal value, and a quiet refresh would redraw every row for nothing.
            if self.due != newDue { self.due = newDue }
            if self.upcoming != newUpcoming { self.upcoming = newUpcoming }
            if self.finished != newFinished { self.finished = newFinished }
            let newUnread = try await store.unreadCount()
            if unread != newUnread { unread = newUnread }
        } catch { self.error = error.localizedDescription }
        if !loaded { loaded = true }
    }

    private func fetch(_ scope: RoutineStore.Scope, total: Int, at moment: Date) async throws -> Bucket {
        Bucket(items: try await store?.page(scope, now: moment, limit: max(bucket(scope).items.count, Self.pageSize)) ?? [], total: total)
    }

    /// Appends the next page of one part. Called as its last row appears.
    func loadMore(_ scope: RoutineStore.Scope) {
        let current = bucket(scope)
        guard current.hasMore, loading.insert(scope).inserted else { return }
        Task {
            defer { loading.remove(scope) }
            guard let page = try? await store?.page(scope, now: now(), limit: Self.pageSize, offset: current.items.count), !page.isEmpty else { return }
            let known = Set(bucket(scope).items.map(\.id))
            switch scope {
            case .due: due.items += page.filter { !known.contains($0.id) }
            case .upcoming: upcoming.items += page.filter { !known.contains($0.id) }
            case .finished: finished.items += page.filter { !known.contains($0.id) }
            }
        }
    }

    /// Whether the routine was saved. A refusal says why in `error`.
    func add(_ draft: RoutineDraft) async -> Bool {
        defer { Task { await load() } }
        do { _ = try await store?.add(draft); started = nil; error = nil; return true } catch { self.error = error.localizedDescription; return false }
    }

    /// Whether a routine's fields were replaced. A refusal says why in `error`.
    func update(_ routine: Routine, _ draft: RoutineDraft) async -> Bool {
        defer { Task { await load() } }
        do { _ = try await store?.update(routine.id, draft); error = nil; return true } catch { self.error = error.localizedDescription; return false }
    }

    private func expireNotices() {
        expiry?.cancel()
        expiry = Task { [noticeLifetime] in
            try? await Task.sleep(for: noticeLifetime)
            guard !Task.isCancelled else { return }
            started = nil
        }
    }

    /// A routine's newest runs, newest first.
    func runs(of routine: Routine) async -> [RoutineRun] { (try? await store?.runs(of: routine.id, limit: Self.historyLimit)) ?? [] }

    /// The person has the routine open, so its results count as seen on every device.
    func markRead(_ routine: Routine) async { try? await store?.markRead(routine: routine.id) }
    /// The person opened a routine run's task, which shows its result.
    func markRead(task: TaskID) async { try? await store?.markRead(task: task) }
    func setEnabled(_ routine: Routine, _ enabled: Bool) async { await setEnabled(id: routine.id, enabled) }
    func setEnabled(id: String, _ enabled: Bool) async { await change { try await $0.setEnabled(id, enabled) } }
    /// A reminder comes up now. A routine runs its prompt now as a task the person is here for, so what needs an approval asks them, whatever its check would find and whether or not it is switched on.
    /// A routine file with steps, and the heartbeat, run through the scheduler instead, since only its launch runs the steps and builds the heartbeat's prompt. It must be switched on.
    func runNow(_ routine: Routine) async {
        let launchedByScheduler = routine.file.map { $0.summary.kind == .heartbeat || !$0.summary.steps.isEmpty } ?? false
        guard routine.action == .prompt, !launchedByScheduler else { return await change { try await $0.runNow(routine.id, now: self.now()) } }
        guard let delegate = delegate() else { error = String(localized: "Rick cannot start a task right now."); return }
        await change { _ = try await $0.startNow(routine.id, via: delegate, now: self.now()); self.started = routine.name; self.expireNotices() }
    }
    func complete(_ routine: Routine) async { await change { _ = try await $0.complete(routine.id, now: self.now()) } }
    func snooze(_ routine: Routine, _ choice: SnoozeChoice) async { await change { try await $0.snooze(routine.id, until: choice.until(from: self.now()), now: self.now()) } }
    func remove(_ routine: Routine) async {
        await change { try await $0.remove(routine.id, stopping: self.delegate()) }
        if error == nil, routine.isFollowUp, let task = routine.taskID { await release(task) }
    }
    /// Approves a routine file's shell steps and allowances, which the engine shows as one card to answer.
    func approve(_ routine: Routine) async { await change { _ in try await self.approveFile(routine.id) } }
    /// The shell commands of a routine file exactly as written, for showing them whole. Empty for a row with no file or a file that does not parse. O(file bytes).
    func shellCommands(of routine: Routine) async -> [String] {
        guard routine.file != nil, let text = try? await store?.fileText(of: routine.id), case .success(let file) = RoutineFile.parse(text, fileName: routine.file?.summary.fileName ?? "", kind: routine.file?.summary.kind ?? .routine) else { return [] }
        return file.shellCommands
    }
    /// Takes one grant back from the routine, or all of them when none is named.
    func revoke(_ routine: Routine, grant: ApprovalGrant? = nil) async { await change { try await $0.revoke(routine.id, grants: grant.map { [$0.id] }) } }

    private func change(_ body: (RoutineStore) async throws -> Void) async {
        guard let store else { return }
        do { try await body(store); error = nil } catch { self.error = error.localizedDescription }
        await load()
    }

    /// What a run did, in the words of the mockup: a quiet check says nothing changed, and a run says how it ended.
    static func outcome(_ run: RoutineRun, check: RoutineCheck?, action: RoutineAction = .prompt) -> String {
        switch run.kind {
        case .quiet:
            return run.note == RoutineRun.nothingChanged || run.note.isEmpty
                ? String(localized: "Quiet check, no change")
                : String(localized: "Quiet check, no change: \(run.note)")
        case .skipped:
            return run.note.isEmpty ? String(localized: "Skipped") : run.note
        case .ran:
            let how: String = switch run.taskStatus {
            case _ where run.taskBlocked != nil: String(localized: "Blocked, needs approval")
            case .queued, .running: String(localized: "Running now")
            case .waiting: String(localized: "Waiting for something to happen")
            case .needsInput, .needsApproval, .paused: String(localized: "Needs a look")
            case .completed: check == nil ? String(localized: "Ran") : String(localized: "Quiet check, changed")
            case .failed: run.taskOutcome == .interrupted ? String(localized: "Interrupted") : run.taskOutcome == .limitReached ? String(localized: "Stopped at its limit") : String(localized: "Failed")
            case .cancelled: String(localized: "Stopped")
            case nil: action == .remind ? String(localized: "Reminded") : String(localized: "Ran")
            }
            return how
        }
    }

    static func lastLine(_ routine: Routine) -> String {
        guard let run = routine.lastRun else { return String(localized: "Has not run yet") }
        let when = run.startedAt.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "\(outcome(run, check: routine.check, action: routine.action)) · \(when)", comment: "A routine's last run: what happened, then when")
    }

    /// How a run ended, for the dot beside it.
    enum Health {
        case running, ok, quiet, blocked, failed

        var color: Color {
            switch self {
            case .running: .rickAccent
            case .ok: .rickSuccess
            case .quiet: .rickTextTertiary
            case .blocked: .rickWarning
            case .failed: .rickError
            }
        }

        var label: String {
            switch self {
            case .running: String(localized: "Running", comment: "Routine run status")
            case .ok: String(localized: "Ran", comment: "Routine run status")
            case .quiet: String(localized: "Quiet", comment: "Routine run status")
            case .blocked: String(localized: "Blocked", comment: "Routine run status")
            case .failed: String(localized: "Failed", comment: "Status of a run that failed")
            }
        }
    }

    static func health(_ run: RoutineRun) -> Health {
        if run.taskBlocked != nil { return .blocked }
        switch run.kind {
        case .quiet, .skipped: return .quiet
        case .ran:
            switch run.taskStatus {
            case .queued, .running, .waiting: return .running
            case .needsInput, .needsApproval, .paused: return .blocked
            case .failed, .cancelled: return .failed
            case .completed, nil: return .ok
            }
        }
    }

    /// "Next: Mon, Nov 9 at 9:00 AM, ..." for the next few times the schedule fires in `zone`; nil when it never fires again.
    static func preview(_ schedule: RoutineSchedule, in zone: TimeZone, after now: Date = .now) -> String? {
        let times = ScheduleService.fires(schedule.next(after: now, in: zone), schedule, in: zone)
        guard !times.isEmpty else { return nil }
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone)
        let list = times.map { $0.formatted(style) }.formatted(.list(type: .and, width: .narrow))
        return String(localized: "Next: \(list)", comment: "Next few times a routine runs")
    }

    /// Where an item stands: finished, snoozed, off, waiting on the person, or when it comes next.
    static func nextLine(_ routine: Routine, system: TimeZone = .autoupdatingCurrent) -> String {
        let zone = routine.timeZone(system: system)
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone)
        switch routine.status {
        case .done: return String(localized: "Done \((routine.completedAt ?? routine.createdAt).formatted(style))")
        case .dismissed: return String(localized: "Dismissed")
        case .snoozed where routine.nextAt != nil: return String(localized: "Snoozed until \(routine.nextAt!.formatted(style))")
        case .open, .snoozed: break
        }
        guard routine.enabled else { return String(localized: "Off") }
        // The schedule summary beside this line already gives a daily time, so a date on that time needs only the date.
        func stamp(_ date: Date) -> String {
            guard routine.repeats, case .daily(let hour, let minute, _) = routine.schedule else { return date.formatted(style) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return date.formatted(calendar.component(.hour, from: date) == hour && calendar.component(.minute, from: date) == minute ? Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone) : style)
        }
        if routine.action == .remind, let surfaced = routine.notifiedAt { return String(localized: "Due \(stamp(surfaced))") }
        guard let next = routine.nextAt else { return String(localized: "Nothing more") }
        return routine.action == .remind ? String(localized: "Reminds \(stamp(next))") : String(localized: "Next run \(stamp(next))")
    }
}

extension RoutineLocation {
    var title: String {
        switch self {
        case .needsMac: String(localized: "This Mac", comment: "Where a routine runs: only on the Mac")
        case .anyDevice: String(localized: "Mac or iPhone", comment: "Where a routine runs: the Mac, or an iPhone when the Mac is asleep")
        }
    }
}

extension RoutineNotify {
    var title: String {
        switch self {
        case .always: String(localized: "Every time", comment: "A routine tells the person after each run")
        case .worthIt: String(localized: "Only when it matters", comment: "A routine tells the person only when its result is worth it")
        case .silent: String(localized: "Never", comment: "A routine never tells the person; the result is in its chat")
        }
    }
}

/// What the reminder form holds. Kept apart from the view so the draft it makes can be checked without one.
/// A follow-up is edited here too, and what the form has no field for (its zone, missed-run rule and options) is kept as it was.
struct ReminderForm: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case every = "Every", daily = "Daily", once = "Once"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .every: String(localized: "Every", comment: "Routine schedule: repeats at an interval")
            case .daily: String(localized: "Daily", comment: "Routine schedule: at a time of day")
            case .once: String(localized: "Once", comment: "Routine schedule: one time")
            }
        }
    }
    enum Unit: String, CaseIterable, Identifiable {
        case minutes, hours, days
        var id: String { rawValue }
        var seconds: Int { self == .minutes ? 60 : self == .hours ? 3600 : 86400 }
        var title: String {
            switch self {
            case .minutes: String(localized: "minutes", comment: "Unit of a routine interval")
            case .hours: String(localized: "hours", comment: "Unit of a routine interval")
            case .days: String(localized: "days", comment: "Unit of a routine interval")
            }
        }
    }
    var name = ""
    var note = ""
    var kind = Kind.once
    var amount = 1
    var unit = Unit.hours
    var time = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: .now) ?? .now
    var days: Set<Int> = []
    var moment = Date.now.addingTimeInterval(3600)
    private var action = RoutineAction.remind
    private var zone: String?
    private var missed = MissedPolicy.run
    private var options = RoutineOptions()

    /// A follow-up runs a prompt when the time comes, once.
    var isFollowUp: Bool { action == .prompt }
    var canSave: Bool { !name.allSatisfy(\.isWhitespace) }

    func draft(calendar: Calendar = .current) -> RoutineDraft {
        let schedule: RoutineSchedule
        switch kind {
        case .every: schedule = .every(seconds: max(amount, 1) * unit.seconds)
        case .daily: schedule = .daily(hour: calendar.component(.hour, from: time), minute: calendar.component(.minute, from: time), weekdays: days.sorted())
        case .once: schedule = .once(moment)
        }
        return RoutineDraft(name: name, prompt: note, schedule: schedule, zone: zone, missed: missed, action: action, options: options)
    }
}

extension ReminderForm {
    /// The form of a saved reminder or follow-up, so editing it starts from what it does now.
    init(_ routine: Routine, calendar: Calendar = .current) {
        self.init()
        action = routine.action; zone = routine.zone; missed = routine.missed; options = routine.options
        name = routine.name; note = routine.prompt
        switch routine.schedule {
        case .every(let seconds):
            kind = .every
            if seconds % 86_400 == 0 { amount = seconds / 86_400; unit = .days }
            else if seconds % 3_600 == 0 { amount = seconds / 3_600; unit = .hours }
            else { amount = max(seconds / 60, 1); unit = .minutes }
        case .daily(let hour, let minute, let weekdays):
            kind = .daily; days = Set(weekdays)
            time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? time
        case .once(let date):
            kind = .once; moment = date
        default: break
        }
    }
}

/// Every field a reminder takes, for the Add form and for editing one in place.
struct ReminderFormFields: View {
    @Binding var form: ReminderForm

    var body: some View {
        let draft = form.draft()
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if form.isFollowUp {
                RickTextField("Name", text: $form.name)
                RickTextField("What should Rick do?", text: $form.note, lines: 2...6, returnInsertsNewline: true, writingTools: true)
            } else {
                RickTextField("What to remind you of", text: $form.name, lines: 1...3)
                RickTextField("Note (optional)", text: $form.note, lines: 1...4, returnInsertsNewline: true, writingTools: true)
                RickSegmented(label: "Schedule", options: ReminderForm.Kind.allCases, selection: $form.kind, title: \.title)
            }
            schedule
            if let line = RoutinesModel.preview(draft.schedule, in: draft.zone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent) { Text(line).settingsFootnote(.rickTextSecondary) }
        }
    }

    @ViewBuilder private var schedule: some View {
        switch form.kind {
        case .every:
            HStack(spacing: RickSpacing.md) {
                RickStepper(label: "Repeat every", value: $form.amount, range: 1...999)
                SettingsMenu(selection: $form.unit, options: ReminderForm.Unit.allCases, title: \.title)
            }
        case .daily:
            DatePicker("At", selection: $form.time, displayedComponents: .hourAndMinute)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: RickSpacing.xs)], alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(1...7, id: \.self) { day in
                    let chosen = form.days.contains(day)
                    Button { if chosen { form.days.remove(day) } else { form.days.insert(day) } } label: {
                        Text(Calendar.current.shortWeekdaySymbols[day - 1]).font(.rickCaption).lineLimit(1)
                            .foregroundStyle(chosen ? Color.rickTextPrimary : Color.rickTextSecondary)
                            .padding(.vertical, RickSpacing.xs).frame(maxWidth: .infinity)
                            .background(Capsule().fill(chosen ? Color.rickAccent : Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
                            .rickHitTarget()
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            (form.days.isEmpty ? Text("Every day") : Text("Only the days chosen")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        case .once:
            DatePicker("At", selection: $form.moment, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
        }
    }
}

/// What the last run says, above a list of routines.
struct RoutineNotices: View {
    let model: RoutinesModel

    var body: some View {
        if let started = model.started {
            Text("Started “\(started)” with you here. Anything it needs approval for asks you.").settingsFootnote(.rickTextSecondary)
        }
    }
}
