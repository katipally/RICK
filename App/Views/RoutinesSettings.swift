import AppKit
import RChat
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

    func setEnabled(_ routine: Routine, _ enabled: Bool) async { await change { try await $0.setEnabled(routine.id, enabled) } }
    func runNow(_ routine: Routine) async { await change { try await $0.runNow(routine.id) } }
    func remove(_ routine: Routine) async { await change { try await $0.remove(routine.id) } }

    /// Runs the prompt as a task the person is here for, so what needs an approval asks them instead of being declined.
    func runWithMe(_ routine: Routine) async {
        guard let delegate = delegate() else { error = String(localized: "Rick cannot start a task right now."); return }
        do { _ = try await delegate.start(brief: routine.prompt, userWords: "", history: [], from: nil); started = routine.name; error = nil } catch { self.error = error.localizedDescription }
    }

    private func change(_ body: (RoutineStore) async throws -> Void) async {
        guard let store else { return }
        do { try await body(store); error = nil } catch { self.error = error.localizedDescription }
        await load()
    }

    /// What the last run did, in the words of the mockup: a quiet check says nothing changed, and a run says how it ended.
    static func lastLine(_ routine: Routine) -> String {
        guard let run = routine.lastRun else { return String(localized: "Has not run yet") }
        let when = run.startedAt.formatted(date: .abbreviated, time: .shortened)
        switch run.kind {
        case .quiet:
            return run.note == RoutineRun.nothingChanged || run.note.isEmpty
                ? String(localized: "Quiet check, no change · \(when)")
                : String(localized: "Quiet check, no change: \(run.note) · \(when)")
        case .skipped:
            let reason = run.note.isEmpty ? String(localized: "Skipped") : run.note
            return String(localized: "\(reason) · \(when)", comment: "A routine's last run: what happened, then when")
        case .ran:
            let how: String = switch run.taskStatus {
            case _ where run.taskBlocked != nil: String(localized: "Blocked, needs approval")
            case .queued, .running: String(localized: "Running now")
            case .waiting: String(localized: "Waiting for something to happen")
            case .needsInput, .needsApproval, .paused: String(localized: "Needs a look")
            case .completed: routine.check == nil ? String(localized: "Ran") : String(localized: "Quiet check, changed")
            case .failed: run.taskOutcome == .interrupted ? String(localized: "Interrupted") : run.taskOutcome == .limitReached ? String(localized: "Stopped at its limit") : String(localized: "Failed")
            case .cancelled: String(localized: "Stopped")
            case nil: String(localized: "Ran")
            }
            return String(localized: "\(how) · \(when)", comment: "A routine's last run: what happened, then when")
        }
    }

    static func nextLine(_ routine: Routine, system: TimeZone = .autoupdatingCurrent) -> String {
        guard routine.enabled else { return String(localized: "Off") }
        guard let next = routine.nextAt else { return String(localized: "Done") }
        return String(localized: "Next run \(next.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: routine.timeZone(system: system))))")
    }

    static func modeLine(_ routine: Routine) -> String {
        routine.check.map { String(localized: "Quiet check: runs only \($0.summary)") } ?? String(localized: "Runs every time")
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
    var runWhenMissed = true
    var watching = false
    var watch = Watch.file
    var path = ""
    var lookAheadHours = RoutineCheck.defaultLookAhead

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
        return RoutineDraft(name: name, prompt: prompt, schedule: schedule, zone: pinZone ? calendar.timeZone.identifier : nil, missed: runWhenMissed ? .run : .skip, check: watching ? check : nil)
    }
}

struct RoutinesSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.settingsReport) private var report
    @State private var model: RoutinesModel
    @State private var form = RoutineForm()
    @State private var adding = false
    @State private var removing: Routine?

    init(core: RickCore) {
        self.core = core
        _model = State(initialValue: RoutinesModel(store: RoutineStore(database: core.database), delegate: { [weak core] in core?.delegate }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "Routines", actionTitle: adding ? "Cancel" : "Add") { adding.toggle(); if !adding { form = RoutineForm() } }
            Text("Rick runs these on a schedule with nobody watching, so anything that needs your approval is denied. Text a routine reads is never treated as instructions. A quiet check looks in code first and only calls the model when something changed.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            if adding { addForm }
            if let added = model.added { addedOffer(added) }
            if let started = model.started {
                Text("Started “\(started)” with you here. Anything it needs approval for asks you.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if !model.loaded {
                ProgressView().controlSize(.small)
            } else if model.routines.isEmpty && !adding {
                Text("No routines yet. Add one to have Rick check something on a schedule, for example your calendar every weekday at 8:00.")
                    .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            LazyVStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(model.routines) { row($0) } }
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await model.load()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onChange(of: model.error) { if let message = model.error { report.fail(message) } }
        .confirmationDialog("Remove \"\(removing?.name ?? "")\"?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { routine in
            Button("Remove", role: .destructive) { Task { await model.remove(routine) } }
        } message: { _ in Text("Its run history goes with it.") }
    }

    private func row(_ routine: Routine) -> some View {
        let zone = routine.timeZone(system: .autoupdatingCurrent)
        return HStack(alignment: .top, spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(routine.name).font(.rickRow).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(routine.schedule.summary(in: zone) + " · " + RoutinesModel.nextLine(routine)).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                Text(RoutinesModel.modeLine(routine)).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                Text(RoutinesModel.lastLine(routine)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
                if let blocked = routine.lastRun?.taskBlocked { Text(blocked).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                Text(routine.prompt).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                Toggle("On", isOn: Binding(get: { routine.enabled }, set: { value in Task { await model.setEnabled(routine, value) } })).labelsHidden()
                    .accessibilityLabel("\(routine.name) on or off")
                Button("Run now") { Task { await model.runNow(routine) } }.disabled(!routine.enabled)
                Button("Run now with me") { Task { await model.runWithMe(routine) } }
                Button("Remove", role: .destructive) { removing = routine }
            }.controlSize(.small)
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    private func addedOffer(_ routine: Routine) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("“\(routine.name)” runs on its own with nobody watching, so anything that asks for your approval is blocked. Run it once now with you here to see what it needs.")
                .font(.rickCaption).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Run once now with me") { Task { await model.runWithMe(routine); model.added = nil } }
                Button("Not now") { model.added = nil }
            }.controlSize(.small)
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            TextField("Name", text: $form.name).rickField()
            TextField("What should Rick do?", text: $form.prompt, axis: .vertical).lineLimit(2...6).rickField()
            RickSegmented(label: "Schedule", options: RoutineForm.Kind.allCases, selection: $form.kind, title: \.title)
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
            Toggle("Keep \(TimeZone.autoupdatingCurrent.identifier) when I travel", isOn: $form.pinZone)
            Toggle("If Rick was off at that time, run once when it is back", isOn: $form.runWhenMissed)
            Toggle("Quiet check: only run when something changes", isOn: $form.watching)
            if form.watching {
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
                case .calendar:
                    SettingsRow("Look ahead") { RickStepper(label: "Look ahead", value: $form.lookAheadHours, range: 1...RoutineCheck.maxLookAhead, format: { String(localized: "\($0) hours", comment: "Look-ahead window of a calendar check") }) }
                    Text("Uses the Calendar access Rick already has. Without it the check stays quiet.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                case .tasks:
                    Text("Routine runs do not count, so a routine cannot start itself.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            HStack {
                Spacer(minLength: 0)
                Button("Add routine") {
                    Task { if await model.add(form.draft()) { form = RoutineForm(); adding = false } }
                }.keyboardShortcut(.defaultAction)
            }
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}
