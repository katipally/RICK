import RDesign
import RStore
import SwiftUI

/// Makes a routine, or changes one. It saves to the local store and iCloud carries it to the Mac, which owns its schedule and runs it. What the form has no field for (a goal's link) is kept as it was.
struct RoutineEditor: View {
    /// The routine being changed, nil when making a new one.
    let routine: Routine?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var form: RoutineEditorForm
    @State private var saving = false
    private enum Field { case name, prompt }
    @FocusState private var focus: Field?

    init(routine: Routine? = nil) {
        self.routine = routine
        _form = State(initialValue: routine.map { RoutineEditorForm($0) } ?? RoutineEditorForm())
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
                    TextField("Name", text: $form.name)
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .prompt }
                    TextField("What should Rick do?", text: $form.prompt, axis: .vertical).lineLimit(2...10)
                        .focused($focus, equals: .prompt)
                        .submitLabel(.done)
                }
                .listRowBackground(Color.rickSurface)
                schedule
                trigger
                options
                if let problem {
                    Section { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.warning.symbol) }.font(.rickCaption).foregroundStyle(Color.rickWarning) }
                        .listRowBackground(Color.rickWarning.opacity(RickOpacity.wash))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.rickSolid)
            .navigationTitle(routine == nil ? Text("New routine") : Text("Edit routine"))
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
                ForEach(RoutineEditorForm.Kind.allCases) { Text($0.title).tag($0) }
            }
            switch form.kind {
            case .every:
                Stepper(value: $form.amount, in: 1...999) { Text("Every \(form.amount)") }
                Picker("Unit", selection: $form.unit) { ForEach(RoutineEditorForm.Unit.allCases) { Text($0.title).tag($0) } }
            case .daily:
                DatePicker("At", selection: $form.time, displayedComponents: .hourAndMinute)
                weekdays
            case .once:
                DatePicker("At", selection: $form.moment, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
            }
            Toggle("If Rick was off at that time, run once when it is back", isOn: $form.runWhenMissed).tint(Color.rickAccent)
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

    private var trigger: some View {
        Section {
            Picker("Run when", selection: $form.watch) {
                ForEach(RoutineEditorForm.Watch.allCases.filter { $0 != .file || form.watchesFile }) { Text($0.title).tag($0) }
            }
            switch form.watch {
            case .always, .file: EmptyView()
            case .calendar: Stepper(value: $form.lookAheadHours, in: 1...RoutineCheck.maxLookAhead) { Text("Looks \(form.lookAheadHours) hours ahead") }
            case .calendarLead:
                Stepper(value: $form.leadMinutes, in: 1...RoutineCheck.maxLead, step: 5) { Text("\(form.leadMinutes) minutes before") }
                TextField("Only events about (optional)", text: $form.query).submitLabel(.done)
            case .mail, .messages: TextField("Only about (optional)", text: $form.query).submitLabel(.done)
            case .tasks: EmptyView()
            }
        } header: { RickSectionHeader(title: "Only when").textCase(nil) } footer: {
            Text("The Mac checks this at each time, so a run happens only when something changed. A watched file is set on the Mac.").font(.rickFootnote)
        }
        .listRowBackground(Color.rickSurface)
    }

    private var minutes: Binding<Int> { Binding(get: { form.options.minutes ?? 30 }, set: { form.options.minutes = $0 }) }
    private var tokens: Binding<Int> { Binding(get: { form.options.tokens ?? 100_000 }, set: { form.options.tokens = $0 }) }
    private var parkHours: Binding<Int> { Binding(get: { max(form.options.parkMinutes / 60, 1) }, set: { form.options.parkMinutes = $0 * 60 }) }
    private var retryMinutes: Binding<Int> { Binding(get: { max(form.options.retryBackoff / 60, 1) }, set: { form.options.retryBackoff = $0 * 60 }) }
    private var model: Binding<String> { Binding(get: { form.options.model ?? "" }, set: { form.options.model = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }) }

    private var options: some View {
        Section {
            Picker("Runs on", selection: $form.options.location) {
                Text("Your Mac").tag(RoutineLocation.needsMac)
                Text("Mac or iPhone").tag(RoutineLocation.anyDevice)
            }
            Picker("Tells you", selection: $form.options.notify) {
                Text("Every time").tag(RoutineNotify.always)
                Text("Only when it matters").tag(RoutineNotify.worthIt)
                Text("Never").tag(RoutineNotify.silent)
            }
            Toggle("Limit how long a run takes", isOn: Binding(get: { form.options.minutes != nil }, set: { form.options.minutes = $0 ? 30 : nil })).tint(Color.rickAccent)
            if form.options.minutes != nil { Stepper(value: minutes, in: 1...RoutineOptions.maxMinutes, step: 5) { Text("\(minutes.wrappedValue) minutes") } }
            Toggle("Limit the tokens a run uses", isOn: Binding(get: { form.options.tokens != nil }, set: { form.options.tokens = $0 ? 100_000 : nil })).tint(Color.rickAccent)
            if form.options.tokens != nil { Stepper(value: tokens, in: RoutineOptions.minTokens...RoutineOptions.maxTokens, step: 10_000) { Text("\(tokens.wrappedValue.formatted()) tokens") } }
            TextField("Model for this routine (optional)", text: model).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
            Stepper(value: $form.options.retries, in: 0...RoutineOptions.maxRetries) { form.options.retries == 0 ? Text("No retries") : Text("Retries after a failure: \(form.options.retries)") }
            if form.options.retries > 0 { Stepper(value: retryMinutes, in: 1...RoutineOptions.maxBackoff / 60, step: 5) { Text("First retry after \(retryMinutes.wrappedValue) minutes") } }
            Stepper(value: parkHours, in: 1...RoutineOptions.maxPark / 60) { Text("Waits \(parkHours.wrappedValue) hours for your approval") }
        } header: { RickSectionHeader(title: "How it runs").textCase(nil) } footer: {
            Text("An action that needs you waits on your Mac and here, then is declined and skipped. With no model named, it runs the model you selected.").font(.rickFootnote)
        }
        .listRowBackground(Color.rickSurface)
    }
}

/// What the editor holds. The draft it makes keeps the routine's zone and the options the form has no field for.
struct RoutineEditorForm: Equatable {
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

    enum Watch: String, CaseIterable, Identifiable {
        case always, file, calendar, calendarLead, mail, messages, tasks
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .always: "Always"
            case .file: "A file changes, set on the Mac"
            case .calendar: "My calendar changes"
            case .calendarLead: "An event is about to start"
            case .mail: "Mail changes"
            case .messages: "Messages change"
            case .tasks: "A task of Rick's finishes"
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
    var moment = Date.now.addingTimeInterval(3_600)
    var runWhenMissed = true
    var watch = Watch.always
    var lookAheadHours = RoutineCheck.defaultLookAhead
    var leadMinutes = 15
    var query = ""
    var options = RoutineOptions()
    private var zone: String?
    /// A watched file is set on the Mac, so an edit keeps it instead of dropping it.
    private var file: RoutineCheck?
    var watchesFile: Bool { file != nil }

    init() {}

    init(_ routine: Routine, calendar: Calendar = .current) {
        name = routine.name; prompt = routine.prompt; runWhenMissed = routine.missed == .run; options = routine.options; zone = routine.zone
        switch routine.schedule {
        case .every(let seconds):
            kind = .every
            if seconds % 86_400 == 0 { amount = seconds / 86_400; unit = .days } else if seconds % 3_600 == 0 { amount = seconds / 3_600; unit = .hours } else { amount = max(seconds / 60, 1); unit = .minutes }
        case .daily(let hour, let minute, let weekdays):
            kind = .daily; days = Set(weekdays)
            time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? time
        case .once(let date): kind = .once; moment = date
        }
        switch routine.check {
        case nil: break
        case .fileChanged?: file = routine.check; watch = .file
        case .calendarChanged(let hours)?: watch = .calendar; lookAheadHours = hours
        case .calendarLead(let minutes, let words)?: watch = .calendarLead; leadMinutes = minutes; query = words ?? ""
        case .mailChanged(let words)?: watch = .mail; query = words ?? ""
        case .messagesChanged(let words)?: watch = .messages; query = words ?? ""
        case .taskFinished?: watch = .tasks
        }
    }

    func draft(calendar: Calendar = .current) -> RoutineDraft {
        let schedule: RoutineSchedule
        switch kind {
        case .every: schedule = .every(seconds: max(amount, 1) * unit.seconds)
        case .daily: schedule = .daily(hour: calendar.component(.hour, from: time), minute: calendar.component(.minute, from: time), weekdays: days.sorted())
        case .once: schedule = .once(moment)
        }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let check: RoutineCheck? = switch watch {
        case .always: nil
        case .file: file
        case .calendar: .calendarChanged(hours: lookAheadHours)
        case .calendarLead: .calendarLead(minutes: leadMinutes, query: words)
        case .mail: .mailChanged(query: words)
        case .messages: .messagesChanged(query: words)
        case .tasks: .taskFinished
        }
        return RoutineDraft(name: name, prompt: prompt, schedule: schedule, zone: zone, missed: runWhenMissed ? .run : .skip, check: check, options: options)
    }

    /// Why the routine cannot be saved yet, in the store's own words.
    var problem: String? {
        do { try RoutineStore.validate(draft(), checkTime: false) } catch let error as RoutineError { return error.message } catch { return error.localizedDescription }
        return nil
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
