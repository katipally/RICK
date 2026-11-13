import AppKit
import RChat
import REngine
import RStore
import SwiftUI

@MainActor @Observable
final class RoutinesModel {
    private(set) var routines: [Routine] = []
    private(set) var loaded = false
    var error: String?
    /// The routine just saved, until the person answers the offer to run it once with them.
    var added: Routine?
    /// The routine last started with the person here, for the pane to say so.
    private(set) var started: String?
    /// The words last handed to Rick to set up as a routine, until the person starts something else.
    private(set) var asked: String?
    static let historyLimit = 10
    /// How long "Started" and "Asked" stay up before they clear themselves.
    var noticeLifetime = Duration.seconds(12)
    @ObservationIgnored private var expiry: Task<Void, Never>?
    let store: RoutineStore?
    private let delegate: () -> (any TaskDelegating)?

    init(store: RoutineStore?, delegate: @escaping () -> (any TaskDelegating)? = { nil }) { self.store = store; self.delegate = delegate }

    func load() async {
        do { routines = try await store?.list() ?? [] } catch { self.error = error.localizedDescription }
        loaded = true
    }

    /// Whether the routine was saved. A refusal says why in `error`.
    func add(_ draft: RoutineDraft) async -> Bool {
        defer { Task { await load() } }
        do { added = try await store?.add(draft); started = nil; error = nil; return true } catch { self.error = error.localizedDescription; return false }
    }

    /// Whether a routine's fields were replaced. A refusal says why in `error`.
    func update(_ routine: Routine, _ draft: RoutineDraft) async -> Bool {
        defer { Task { await load() } }
        do { _ = try await store?.update(routine.id, draft); error = nil; return true } catch { self.error = error.localizedDescription; return false }
    }

    /// Hands plain words to Rick as a task the person is here for. Rick sets the routine up with its schedule tool, and the card that asks them to approve it shows in Chat.
    func ask(_ words: String) async -> Bool {
        guard let delegate = delegate() else { error = String(localized: "Rick cannot start a task right now."); return false }
        do { _ = try await delegate.start(brief: Self.setupBrief(words), userWords: words, history: [], from: nil); asked = words; started = nil; error = nil; expireNotices(); return true } catch { self.error = error.localizedDescription; return false }
    }

    private func expireNotices() {
        expiry?.cancel()
        expiry = Task { [noticeLifetime] in
            try? await Task.sleep(for: noticeLifetime)
            guard !Task.isCancelled else { return }
            started = nil; asked = nil
        }
    }

    static func setupBrief(_ words: String) -> String {
        "\(words)\n\nThe user wants a routine, a task that repeats on its own. Create it now with the schedule tool, action routine: a short title, when it first runs, how it repeats, and in note what to do each time. The first line is their words."
    }

    /// A routine's newest runs, newest first.
    func runs(of routine: Routine) async -> [RoutineRun] { (try? await store?.runs(of: routine.id, limit: Self.historyLimit)) ?? [] }

    func setEnabled(_ routine: Routine, _ enabled: Bool) async { await change { try await $0.setEnabled(routine.id, enabled) } }
    func runNow(_ routine: Routine) async { await change { try await $0.runNow(routine.id) } }
    func remove(_ routine: Routine) async { await change { try await $0.remove(routine.id) } }
    /// Takes one grant back from the routine, or all of them when none is named.
    func revoke(_ routine: Routine, grant: ApprovalGrant? = nil) async { await change { try await $0.revoke(routine.id, grants: grant.map { [$0.id] }) } }

    /// Runs the prompt as a task the person is here for, so what needs an approval asks them instead of being declined.
    func runWithMe(_ routine: Routine) async {
        guard let delegate = delegate() else { error = String(localized: "Rick cannot start a task right now."); return }
        do { _ = try await delegate.start(routine: routine.id, brief: "\(routine.name)\n\n\(routine.prompt)", from: nil); started = routine.name; error = nil; expireNotices() } catch { self.error = error.localizedDescription }
    }

    private func change(_ body: (RoutineStore) async throws -> Void) async {
        guard let store else { return }
        do { try await body(store); error = nil } catch { self.error = error.localizedDescription }
        await load()
    }

    /// What a run did, in the words of the mockup: a quiet check says nothing changed, and a run says how it ended.
    static func outcome(_ run: RoutineRun, check: RoutineCheck?) -> String {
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
            case nil: String(localized: "Ran")
            }
            return how
        }
    }

    static func lastLine(_ routine: Routine) -> String {
        guard let run = routine.lastRun else { return String(localized: "Has not run yet") }
        let when = run.startedAt.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "\(outcome(run, check: routine.check)) · \(when)", comment: "A routine's last run: what happened, then when")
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
            case .failed: String(localized: "Failed", comment: "Routine run status")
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

    static func nextLine(_ routine: Routine, system: TimeZone = .autoupdatingCurrent) -> String {
        guard routine.enabled else { return String(localized: "Off") }
        guard let next = routine.nextAt else { return String(localized: "Done") }
        return String(localized: "Next run \(next.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: routine.timeZone(system: system))))")
    }
}

/// What the Add form holds. Kept apart from the view so the draft it makes can be checked without one.
struct RoutineForm: Equatable {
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
    enum Watch: String, CaseIterable, Identifiable {
        case file = "A file changes", calendar = "My calendar changes", tasks = "A task of Rick's finishes"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .file: String(localized: "A file changes")
            case .calendar: String(localized: "My calendar changes")
            case .tasks: String(localized: "A task of Rick's finishes")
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
    var prompt = ""
    var kind = Kind.daily
    var amount = 1
    var unit = Unit.hours
    var time = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: .now) ?? .now
    var days: Set<Int> = []
    var moment = Date.now.addingTimeInterval(3600)
    var pinZone = false
    /// The zone a routine already pinned, kept when it is edited somewhere else.
    var pinnedZone: String?
    var runWhenMissed = true
    var watching = false
    var watch = Watch.file
    var path = ""
    var lookAheadHours = RoutineCheck.defaultLookAhead

    /// Why a quiet check on a file cannot be saved yet.
    var problem: String? {
        guard watching, watch == .file else { return nil }
        let file = (path as NSString).expandingTildeInPath
        if file.isEmpty { return String(localized: "Choose the file to watch.") }
        return FileManager.default.fileExists(atPath: file) ? nil : String(localized: "Rick can’t find that file.")
    }

    func draft(calendar: Calendar = .current) -> RoutineDraft {
        let schedule: RoutineSchedule
        switch kind {
        case .every: schedule = .every(seconds: max(amount, 1) * unit.seconds)
        case .daily: schedule = .daily(hour: calendar.component(.hour, from: time), minute: calendar.component(.minute, from: time), weekdays: days.sorted())
        case .once: schedule = .once(moment)
        }
        let file = (path as NSString).expandingTildeInPath
        let check: RoutineCheck? = switch watch {
        case .file: file.isEmpty ? nil : .fileChanged(path: file)
        case .calendar: .calendarChanged(hours: lookAheadHours)
        case .tasks: .taskFinished
        }
        return RoutineDraft(name: name, prompt: prompt, schedule: schedule, zone: pinZone ? pinnedZone ?? calendar.timeZone.identifier : nil, missed: runWhenMissed ? .run : .skip, check: watching ? check : nil)
    }
}

extension RoutineForm {
    /// The form of a saved routine, so editing it starts from what it does now.
    init(_ routine: Routine, calendar: Calendar = .current) {
        self.init()
        name = routine.name; prompt = routine.prompt
        runWhenMissed = routine.missed == .run
        pinZone = routine.zone != nil; pinnedZone = routine.zone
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
        }
        guard let check = routine.check else { return }
        watching = true
        switch check {
        case .fileChanged(let file): watch = .file; path = file
        case .calendarChanged(let hours): watch = .calendar; lookAheadHours = hours
        case .taskFinished: watch = .tasks
        }
    }
}

/// Every field a routine takes, for the Add form and for editing one in place.
struct RoutineFormFields: View {
    @Binding var form: RoutineForm

    var body: some View {
        let draft = form.draft()
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            TextField("Name", text: $form.name).rickField()
            TextField("What should Rick do?", text: $form.prompt, axis: .vertical).lineLimit(2...6).rickField().writingToolsBehavior(.complete)
            RickSegmented(label: "Schedule", options: RoutineForm.Kind.allCases, selection: $form.kind, title: \.title)
            schedule
            if let line = RoutinesModel.preview(draft.schedule, in: draft.zone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent) { Text(line).settingsFootnote(.rickTextSecondary) }
            Toggle("Keep \(form.pinnedZone ?? TimeZone.autoupdatingCurrent.identifier) when I travel", isOn: $form.pinZone)
            Toggle("If Rick was off at that time, run once when it is back", isOn: $form.runWhenMissed)
            Toggle("Quiet check: only run when something changes", isOn: $form.watching)
            if form.watching { check }
        }
    }

    @ViewBuilder private var schedule: some View {
        switch form.kind {
        case .every:
            HStack(spacing: RickSpacing.md) {
                RickStepper(label: "Repeat every", value: $form.amount, range: 1...999)
                SettingsMenu(selection: $form.unit, options: RoutineForm.Unit.allCases, title: \.title)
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
                            .contentShape(Capsule())
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            (form.days.isEmpty ? Text("Every day") : Text("Only the days chosen")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        case .once:
            DatePicker("At", selection: $form.moment, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
        }
    }

    @ViewBuilder private var check: some View {
        SettingsRow("Run when") { SettingsMenu(selection: $form.watch, options: RoutineForm.Watch.allCases, title: \.title) }
        switch form.watch {
        case .file:
            HStack {
                TextField("File path", text: $form.path).rickField()
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let url = panel.url { form.path = url.path }
                }
            }
            if let problem = form.problem { Text(problem).font(.rickFootnote).foregroundStyle(Color.rickWarning) }
        case .calendar:
            SettingsRow("Look ahead") { RickStepper(label: "Look ahead", value: $form.lookAheadHours, range: 1...RoutineCheck.maxLookAhead, format: { String(localized: "\($0) hours", comment: "Look-ahead window of a calendar check") }) }
            Text("Uses the Calendar access Rick already has. Without it the check stays quiet.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        case .tasks:
            Text("Routine runs do not count, so a routine cannot start itself.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }
}

/// What the last add, run or request says, above a list of routines.
struct RoutineNotices: View {
    let model: RoutinesModel

    var body: some View {
        if let added = model.added { offer(added) }
        if let started = model.started {
            Text("Started “\(started)” with you here. Anything it needs approval for asks you.").settingsFootnote(.rickTextSecondary)
        }
        if let asked = model.asked {
            Text("Asked Rick to set up “\(asked)”. Approve the card in Chat and it shows here.").settingsFootnote(.rickTextSecondary)
        }
    }

    private func offer(_ routine: Routine) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("“\(routine.name)” runs on its own with nobody watching, so anything that asks for your approval is blocked. Run it once now with you here to see what it needs.")
                .font(.rickCaption).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Run once now with me") { Task { await model.runWithMe(routine); model.added = nil } }
                Button("Not now") { model.added = nil }
            }.controlSize(.small)
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}
