import RStore
import SwiftUI

enum RoutinesSection: String, CaseIterable, Identifiable {
    case routines, oneTime, meetings, memory
    var id: String { rawValue }

    var label: String {
        switch self { case .routines: String(localized: "Routines"); case .oneTime: String(localized: "One-time"); case .meetings: String(localized: "Meetings"); case .memory: String(localized: "Memory") }
    }
}

/// The Routines tab: say a routine in plain words, or build one by hand, then see what repeats and what Rick will do once.
/// One-time holds Rick's reminders and follow-ups, Meetings what Rick recorded, and Memory what Rick remembers.
struct RoutinesTabView: View {
    private static let quietRunRefresh = Duration.seconds(60)
    @Bindable var core: RickCore
    /// Something outside the panel, such as a reminder's notification, asked to see One-time; this shows it and clears this.
    @Binding var oneTimeRequested: Bool
    /// Something outside the panel, such as a suggestion, asked to see Memory; this shows it and clears this.
    @Binding var memoryRequested: Bool
    @Environment(\.rickContentHidden) private var hidden
    @State private var report = SettingsReport()
    @State private var model: RoutinesModel
    @State private var section = RoutinesSection.routines
    @State private var words = ""
    @State private var asking = false
    @State private var form = RoutineForm()
    @State private var expanded: String?
    @State private var removing: Routine?

    init(core: RickCore, oneTimeRequested: Binding<Bool> = .constant(false), memoryRequested: Binding<Bool> = .constant(false)) {
        self.core = core
        _oneTimeRequested = oneTimeRequested
        _memoryRequested = memoryRequested
        _model = State(initialValue: RoutinesModel(store: core.routineStore, delegate: { [weak core] in core?.delegate }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if section == .routines || section == .oneTime { createField }
            RickSegmented(label: "Routines section", options: RoutinesSection.allCases, selection: $section, title: \.label)
            SettingsBanner(report: report)
            switch section {
            case .routines: routines
            case .oneTime: RemindersView(model: core.reminders, onOpenChat: { show(.chat($0)) }, onOpenTask: openTask)
            case .meetings: MeetingsPane(core: core)
            case .memory:
                SettingsPage {
                    LearnedMemory(core: core)
                    MemorySettingsView(core: core)
                }
            }
        }
        .toggleStyle(RickToggleStyle())
        .environment(\.settingsReport, report)
        .onChange(of: oneTimeRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .oneTime
            oneTimeRequested = false
        }
        .onChange(of: memoryRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .memory
            memoryRequested = false
        }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
        .task(id: hidden) {
            guard !hidden else { return }
            // A routine's last run changes with its task (announced) and, for a skipped or quiet run that starts no task, with nothing, so a slow read covers those.
            await ChangeFeed.follow([.rickScheduleChanged, .rickTasksChanged], fallback: Self.quietRunRefresh) { await model.load() }
        }
        .holdsNotchOpen(removing != nil)
        .confirmationDialog("Remove “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { routine in
            Button("Remove", role: .destructive) { Task { await model.remove(routine) } }
        } message: { _ in Text("Its run history goes with it.") }
    }

    private var createField: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            TextField("Every weekday at 9, brief me on my calendar", text: $words, axis: .vertical).lineLimit(1...4).rickField().writingToolsBehavior(.complete).onSubmit(create)
            Button("Create", action: create).buttonStyle(.rick(.primary)).disabled(asking || words.allSatisfy(\.isWhitespace))
        }
    }

    private var routines: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                RoutineNotices(model: model)
                SettingsDisclosure("Custom schedule") {
                    VStack(alignment: .leading, spacing: RickSpacing.sm) {
                        RoutineFormFields(form: $form)
                        HStack {
                            Spacer(minLength: 0)
                            Button("Add routine") { Task { if await model.add(form.draft()) { form = RoutineForm() } } }.buttonStyle(.rick(.primary)).disabled(form.problem != nil)
                        }
                    }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
                }
                Text("Routines run with nobody watching, so anything that needs your approval is blocked. Run one with you here to see what it needs.").settingsFootnote()
                if !model.loaded {
                    ProgressView().controlSize(.small)
                } else if model.routines.isEmpty {
                    RickEmptyState(symbol: "clock.arrow.2.circlepath", title: "No routines yet", message: "Say one above, for example “Every weekday at 9, brief me on my calendar”.")
                        .frame(minHeight: 180)
                }
                // A routine being edited keeps its draft, so the list is not lazy. Rick keeps at most RoutineStore.maxRoutines.
                VStack(alignment: .leading, spacing: RickSpacing.sm) {
                    ForEach(model.routines) { routine in
                        RoutineRow(routine: routine, model: model, expanded: expanded == routine.id, onToggle: { expanded = expanded == routine.id ? nil : routine.id },
                                   onOpenTask: openTask, onRemove: { removing = routine })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, RickSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize)
        .rickScrollEdges()
    }

    private func create() {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !asking else { return }
        asking = true
        model.error = nil
        Task {
            if await model.ask(text) { words = "" }
            asking = false
        }
    }

    private func show(_ link: DeepLink) { Task { await link.show() } }

    private func openTask(_ id: String) {
        Task { if let services = try? await RickRuntime.shared.ready() { services.manager.openTask(id) } }
    }
}
