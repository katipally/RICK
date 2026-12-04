import RDesign
import RStore
import SwiftUI

/// Makes a reminder, or changes one. It saves to the local store and iCloud carries it to the Mac, which owns its schedule and runs it.
/// A routine that runs a prompt is a file on the Mac, so it is made by asking Rick.
struct ReminderEditor: View {
    /// The reminder being changed, nil when making a new one.
    let routine: Routine?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var form: ReminderEditorForm
    @State private var saving = false
    private enum Field { case name, note }
    @FocusState private var focus: Field?

    init(routine: Routine? = nil) {
        self.routine = routine
        _form = State(initialValue: routine.map { ReminderEditorForm($0) } ?? ReminderEditorForm())
    }

    var body: some View {
        NavigationStack {
            let problem = form.problem
            Form {
                if let failure = app.routines.failure {
                    Label { Text(verbatim: failure) } icon: { Image(systemName: RickTone.error.symbol) }
                        .font(.rickCaption)
                        .foregroundStyle(Color.rickError)
                        .listRowBackground(Color.rickError.opacity(RickOpacity.wash))
                }
                Section {
                    TextField("What to remind you of", text: $form.name, axis: .vertical).lineLimit(1...3)
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .note }
                    TextField("Note (optional)", text: $form.note, axis: .vertical).lineLimit(1...10)
                        .focused($focus, equals: .note)
                }
                .listRowBackground(Color.rickSurface)
                schedule
                if let problem {
                    Section { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.warning.symbol) }.font(.rickCaption).foregroundStyle(Color.rickWarning) }
                        .listRowBackground(Color.rickWarning.opacity(RickOpacity.wash))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.rickSolid)
            .navigationTitle(routine == nil ? Text("New reminder") : Text("Edit reminder"))
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { if routine == nil { focus = .name } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(problem != nil || saving) }
            }
        }
    }

    private func save() {
        saving = true
        Task {
            let draft = form.draft()
            let done: Bool
            if let routine { done = await app.routines.update(routine.id, draft) } else { done = await app.routines.add(draft) }
            saving = false
            if done { dismiss() }
        }
    }

    private var schedule: some View {
        Section {
            Picker("Repeats", selection: $form.kind) {
                ForEach(ReminderEditorForm.Kind.allCases) { Text($0.title).tag($0) }
            }
            switch form.kind {
            case .every:
                Stepper(value: $form.amount, in: 1...999) { Text("Every \(form.amount)") }
                Picker("Unit", selection: $form.unit) { ForEach(ReminderEditorForm.Unit.allCases) { Text($0.title).tag($0) } }
            case .daily:
                DatePicker("At", selection: $form.time, displayedComponents: .hourAndMinute)
                weekdays
            case .once:
                DatePicker("At", selection: $form.moment, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
            }
        } header: { RickSectionHeader(title: "When").textCase(nil) }
            .listRowBackground(Color.rickSurface)
    }

    private var weekdays: some View {
        let symbols = Calendar.current.shortWeekdaySymbols
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.xs) { ForEach(1...7, id: \.self) { day in dayButton(day, symbols[day - 1]) } }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: RickSpacing.xs)], alignment: .leading, spacing: RickSpacing.xs) { ForEach(1...7, id: \.self) { day in dayButton(day, symbols[day - 1]) } }
        }
    }

    private func dayButton(_ day: Int, _ symbol: String) -> some View {
        let chosen = form.days.contains(day)
        return Button { if chosen { form.days.remove(day) } else { form.days.insert(day) } } label: {
            Text(verbatim: symbol).font(.rickCaption).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(chosen ? Color.rickTextPrimary : Color.rickTextSecondary)
                .padding(.vertical, RickSpacing.xs).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                .background(Capsule().fill(chosen ? Color.rickAccent : Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// What the editor holds. The draft it makes keeps the reminder's zone, missed-run rule and options, which the form has no field for.
struct ReminderEditorForm: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case every, daily, once
        var id: String { rawValue }
        var title: LocalizedStringKey { switch self { case .every: "Every"; case .daily: "Daily"; case .once: "Once" } }
    }

    enum Unit: String, CaseIterable, Identifiable {
        case minutes, hours, days
        var id: String { rawValue }
        var seconds: Int { self == .minutes ? 60 : self == .hours ? 3_600 : 86_400 }
        var title: LocalizedStringKey { switch self { case .minutes: "minutes"; case .hours: "hours"; case .days: "days" } }
    }

    var name = ""
    var note = ""
    var kind = Kind.once
    var amount = 1
    var unit = Unit.hours
    var time = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: .now) ?? .now
    var days: Set<Int> = []
    var moment = Date.now.addingTimeInterval(3_600)
    private var zone: String?
    private var missed = MissedPolicy.run
    private var options = RoutineOptions()

    init() {}

    init(_ routine: Routine, calendar: Calendar = .current) {
        name = routine.name; note = routine.prompt; zone = routine.zone; missed = routine.missed; options = routine.options
        switch routine.schedule {
        case .every(let seconds):
            kind = .every
            if seconds % 86_400 == 0 { amount = seconds / 86_400; unit = .days } else if seconds % 3_600 == 0 { amount = seconds / 3_600; unit = .hours } else { amount = max(seconds / 60, 1); unit = .minutes }
        case .daily(let hour, let minute, let weekdays):
            kind = .daily; days = Set(weekdays)
            time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? time
        case .once(let date): kind = .once; moment = date
        default: break
        }
    }

    func draft(calendar: Calendar = .current) -> RoutineDraft {
        let schedule: RoutineSchedule
        switch kind {
        case .every: schedule = .every(seconds: max(amount, 1) * unit.seconds)
        case .daily: schedule = .daily(hour: calendar.component(.hour, from: time), minute: calendar.component(.minute, from: time), weekdays: days.sorted())
        case .once: schedule = .once(moment)
        }
        return RoutineDraft(name: name, prompt: note, schedule: schedule, zone: zone, missed: missed, action: .remind, options: options)
    }

    /// Why the reminder cannot be saved yet, in the store's own words.
    var problem: String? {
        do { try RoutineStore.validate(draft(), checkTime: false) } catch let error as RoutineError { return error.message } catch { return error.localizedDescription }
        return nil
    }
}
